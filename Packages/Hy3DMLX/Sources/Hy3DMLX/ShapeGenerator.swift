import Foundation
import CoreGraphics
import MLX

/// High-level, app-facing entry point: load a Hunyuan3D shape checkpoint once, then turn one photo
/// (or up to four tagged views, for Hunyuan3D-2mv) into a mesh entirely on-device (MLX) — no
/// Python, no fixtures, no network. Suitable for the iOS sandbox.
public final class ShapeGenerator {
    public let dit: DiT
    public let vae: VAE
    public let numLatents: Int
    /// The checkpoint carries a `DinoImageEncoderMV` conditioner (Hunyuan3D-2mv family).
    public let isMultiView: Bool
    /// Sampling schedule from the checkpoint's config: ConsistencyFlowMatch (turbo / PCM
    /// distilled, few steps) or plain FlowMatchEuler (standard and guidance-distilled "fast").
    public let usesConsistencyScheduler: Bool
    private let pcmTimesteps: Int
    /// Classifier-free guidance runs the DiT on a cond + uncond batch (2× compute per step);
    /// guidance-distilled checkpoints (fast / turbo) take guidance as an input token instead.
    public var usesCFG: Bool { !dit.guidanceEmbed }
    /// Official step count for this checkpoint family: turbo 5 (mv) / 8 (2.0); flow-match 30.
    public var defaultSteps: Int { usesConsistencyScheduler ? (isMultiView ? 5 : 8) : 30 }
    /// Low-memory mode: the DINOv2 conditioner (~2.3 GB fp16) is dropped right after the views
    /// are encoded and lazily re-read from the checkpoint on the next run, so it is never resident
    /// during denoise / decode. Costs a few seconds of reload per run.
    public let lowMemory: Bool

    private let weightsURL: URL
    private let dtype: DType
    private let quantize: Int
    private var _dino: DINOv2?

    /// The DINOv2 conditioner (re-read from the checkpoint on demand in low-memory mode).
    public func conditioner() throws -> DINOv2 {
        if let d = _dino { return d }
        let d = try Self.loadDINO(weightsURL, dtype: dtype, quantize: quantize)
        _dino = d
        return d
    }

    /// Back-compat accessor for parity tooling; throws if the conditioner cannot be loaded.
    public func dino() throws -> DINOv2 { try conditioner() }

    /// Load a checkpoint (single `.safetensors` + sibling `config.yaml`) and build DiT + VAE + DINOv2.
    /// Weights stay in their on-disk dtype (fp16) — upcasting to fp32 would double resident memory.
    /// `quantize`: 0 = fp16, or 4 / 8 for weights-only quantization of the bulk DiT + DINO linears
    /// (group size 64; VAE, norms, embedders + the projection/skip linears stay fp16).
    public init(weightsURL: URL, dtype: DType = .float16, quantize: Int = 0,
                numLatents: Int = 512, cacheLimitMB: Int = 256, lowMemory: Bool = false) throws {
        MLX.Memory.cacheLimit = cacheLimitMB * 1024 * 1024    // keep the buffer cache off the jetsam limit
        let cfg = Self.readConfig(weightsURL)                 // per-model DiT shape (mini / 2.0 / turbo / mv)
        var weights = try loadArrays(url: weightsURL)          // lazy: tensors load on first eval
        var dw: [String: MLXArray] = [:], vw: [String: MLXArray] = [:]
        for (k, v) in weights {
            let w = v.dtype == dtype ? v : v.asType(dtype)
            if k.hasPrefix("model.") { dw[String(k.dropFirst(6))] = w }
            else if k.hasPrefix("vae.") { vw[String(k.dropFirst(4))] = w }
        }
        let depth = cfg?.depth ?? 8, depthSingle = cfg?.depthSingle ?? 16
        let guidanceEmbed = cfg?.guidanceEmbed ?? false
        // DiT / DINOv2 / VAE look weights up with force-unwraps; check the structure first (key
        // presence is the same for fp16 and quantized files) so a wrong folder (paint weights, a
        // truncated file, a config for another model) fails fast with an error.
        func has(_ d: [String: MLXArray], _ k: String) -> Bool { d[k] != nil || d[k + ".scales"] != nil }
        var missing = ["latent_in.weight", "final_layer.linear.weight",
                       "double_blocks.\(depth - 1).img_attn.qkv.weight",
                       "single_blocks.\(depthSingle - 1).linear1.weight"].filter { !has(dw, $0) }
        if guidanceEmbed {
            missing += ["guidance_in.in_layer.weight", "guidance_in.out_layer.weight"].filter { !has(dw, $0) }
        }
        // Config smaller than the checkpoint would silently drop trailing blocks.
        if cfg != nil {
            missing += ["double_blocks.\(depth).img_attn.qkv.weight", "single_blocks.\(depthSingle).linear1.weight"]
                .filter { has(dw, $0) }.map { "unexpected \($0)" }
        }
        let condKey = Self.condPrefix + "embeddings.patch_embeddings.projection.weight"
        if weights[condKey] == nil { missing.append(condKey) }
        missing += ["post_kl.weight", "geo_decoder.query_proj.weight", "transformer.resblocks.0.attn.c_qkv.weight"]
            .filter { !has(vw, $0) }.map { "vae.\($0)" }
        if !missing.isEmpty {
            throw ShapeCheckpointError.invalid(weightsURL.deletingLastPathComponent().lastPathComponent,
                                               missing: missing)
        }
        // Only the conditioner is still read from `weights`; holding the DiT/VAE entries here
        // too would keep their fp16 buffers alive after quantization.
        weights = weights.filter { $0.key.hasPrefix(Self.condPrefix) }
        let bits = (quantize == 4 || quantize == 8) ? quantize : 4, group = 64
        if quantize == 4 || quantize == 8 {
            // One tensor at a time: load fp16 → pack → free fp16, so the load never holds the
            // full fp16 DiT and its packed copy at once (peak ≈ packed size + one tensor).
            Self.quantizeInPlace(&dw, bits: quantize, group: group,
                skip: ["latent_in", "time_in", "cond_in", "guidance_in", "final_layer", "x_embedder"])
        }
        self.dit = DiT(weights: dw, depth: depth, depthSingle: depthSingle,
                       guidanceEmbed: guidanceEmbed, bits: bits, groupSize: group)
        // The ShapeVAE scale_factor is per-checkpoint (2mini 1.0188…, the 2.0 / 2mv family 0.99909…).
        self.vae = VAE(weights: vw, scaleFactor: cfg?.scaleFactor ?? 1.0188137)
        self.numLatents = cfg?.numLatents ?? numLatents
        self.isMultiView = cfg?.conditioner == "DinoImageEncoderMV"
        self.usesConsistencyScheduler = cfg?.consistency ?? (cfg?.guidanceEmbed ?? false)
        self.pcmTimesteps = cfg?.pcmTimesteps ?? 100
        self.lowMemory = lowMemory
        self.weightsURL = weightsURL
        self.dtype = dtype
        self.quantize = quantize
        self._dino = try Self.loadDINO(weights: &weights, dtype: dtype, quantize: quantize)
    }

    private static let condPrefix = "conditioner.main_image_encoder.model."

    private static func loadDINO(_ url: URL, dtype: DType, quantize: Int) throws -> DINOv2 {
        var all = try loadArrays(url: url)   // lazy; only conditioner tensors are ever evaluated
        return try loadDINO(weights: &all, dtype: dtype, quantize: quantize)
    }

    /// Takes the conditioner tensors out of `weights` (so quantization can free each fp16
    /// tensor as soon as it is packed).
    private static func loadDINO(weights: inout [String: MLXArray], dtype: DType, quantize: Int) throws -> DINOv2 {
        var nw: [String: MLXArray] = [:]
        for k in weights.keys where k.hasPrefix(condPrefix) {
            let v = weights.removeValue(forKey: k)!
            nw[String(k.dropFirst(condPrefix.count))] = v.dtype == dtype ? v : v.asType(dtype)
        }
        let bits = (quantize == 4 || quantize == 8) ? quantize : 4
        if quantize == 4 || quantize == 8 {
            quantizeInPlace(&nw, bits: quantize, group: 64, skip: ["embeddings"])
        }
        return DINOv2(weights: nw, bits: bits, groupSize: 64)
    }

    struct ModelConfig {
        let depth: Int; let depthSingle: Int; let guidanceEmbed: Bool; let numLatents: Int
        let scaleFactor: Float; let conditioner: String?
        /// nil when the config names no scheduler (older bundles): fall back to guidance_embed.
        var consistency: Bool? = nil
        var pcmTimesteps: Int? = nil
    }

    /// Parse the per-model shape params from the checkpoint's sibling `config.yaml`
    /// (so mini / 2.0 / turbo / mv variants all load correctly). Minimal key-scan — no YAML lib.
    static func readConfig(_ weightsURL: URL) -> ModelConfig? {
        let url = weightsURL.deletingLastPathComponent().appendingPathComponent("config.yaml")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        func value(_ key: String) -> String? {
            for raw in text.split(separator: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("\(key):") {
                    let v = line.dropFirst(key.count + 1)
                    return Self.unquote(Self.stripComment(String(v)).trimmingCharacters(in: .whitespaces))
                }
            }
            return nil
        }
        guard let d = value("depth").flatMap({ Int($0) }),
              let ds = value("depth_single_blocks").flatMap({ Int($0) }),
              let nl = value("num_latents").flatMap({ Int($0) }) else { return nil }
        let sf = value("scale_factor").flatMap { Float($0) } ?? 1.0188137142395404
        var c = ModelConfig(depth: d, depthSingle: ds,
                            guidanceEmbed: value("guidance_embed")?.lowercased() == "true",
                            numLatents: nl, scaleFactor: sf, conditioner: value("type"))
        if text.contains("ConsistencyFlowMatchEulerDiscreteScheduler") { c.consistency = true }
        else if text.contains("FlowMatchEulerDiscreteScheduler") { c.consistency = false }
        c.pcmTimesteps = value("pcm_timesteps").flatMap { Int($0) }
        return c
    }

    /// Strip one matching pair of outer single or double quotes from a scalar value.
    static func unquote(_ s: String) -> String {
        guard s.count >= 2, let f = s.first, f == s.last, f == "\"" || f == "'" else { return s }
        return String(s.dropFirst().dropLast())
    }

    /// Strip a YAML `#` comment only when the `#` is outside single or double quotes.
    static func stripComment(_ s: String) -> String {
        var out = ""
        var quote: Character?
        var escaped = false
        for ch in s {
            if let q = quote {
                out.append(ch)
                if escaped { escaped = false }
                else if ch == "\\" { escaped = true }
                else if ch == q { quote = nil }
            } else if ch == "#" {
                break
            } else {
                out.append(ch)
                if ch == "\"" || ch == "'" { quote = ch }
            }
        }
        return out
    }

    /// Whether the checkpoint next to `weightsURL` is a multi-view (2mv) model, without loading it.
    public static func isMultiViewCheckpoint(_ weightsURL: URL) -> Bool {
        readConfig(weightsURL)?.conditioner == "DinoImageEncoderMV"
    }

    /// Whether the checkpoint samples with classifier-free guidance (no guidance embedding),
    /// read from its config without loading it. Used for memory estimates.
    public static func checkpointUsesCFG(_ weightsURL: URL) -> Bool {
        !(readConfig(weightsURL)?.guidanceEmbed ?? false)
    }

    /// Whether the checkpoint samples with the consistency (turbo) schedule, from its config.
    public static func checkpointUsesConsistency(_ weightsURL: URL) -> Bool {
        guard let c = readConfig(weightsURL) else { return false }
        return c.consistency ?? c.guidanceEmbed
    }

    /// Quantize the 2-D linear weights of a sub-model in place, skipping any path in `skip` and any
    /// weight whose input dim isn't a multiple of the group size. Mirrors hy3dmlx.convert._quantize.
    static func quantizeInPlace(_ d: inout [String: MLXArray], bits: Int, group: Int, skip: [String]) {
        let keys = d.keys.filter { k in
            guard k.hasSuffix(".weight"), let v = d[k] else { return false }
            return v.ndim == 2 && v.dim(1) % group == 0 && !skip.contains(where: { k.contains($0) })
        }.sorted()
        for (i, k) in keys.enumerated() {
            guard let v = d.removeValue(forKey: k) else { continue }
            let (wq, scales, biases) = quantized(v, groupSize: group, bits: bits)
            if let biases { eval(wq, scales, biases) } else { eval(wq, scales) }
            d[k] = wq
            d["\(k).scales"] = scales
            if let biases { d["\(k).biases"] = biases }
            if i % 16 == 15 { MLX.Memory.clearCache() }
        }
        eval(Array(d.values))
        MLX.Memory.clearCache()
    }

    static func quantizeWeights(_ d: [String: MLXArray], bits: Int, group: Int,
                                skip: [String]) -> [String: MLXArray] {
        var out = d
        for (k, v) in d where k.hasSuffix(".weight") && v.ndim == 2 && v.dim(1) % group == 0
            && !skip.contains(where: { k.contains($0) }) {
            let (wq, scales, biases) = quantized(v, groupSize: group, bits: bits)
            out[k] = wq
            out["\(k).scales"] = scales
            if let biases { out["\(k).biases"] = biases }
        }
        return out
    }

    public struct Progress: Sendable { public let stage: String; public let fraction: Float }

    /// Timing + memory of the most recent `generate` call (seconds / bytes).
    public struct RunStats: Sendable, Codable {
        public var views = 0
        public var condTokens = 0
        public var conditioningSeconds = 0.0
        public var denoiseSeconds = 0.0
        public var decodeSeconds = 0.0
        public var meshSeconds = 0.0
        public var totalSeconds = 0.0
        /// MLX peak active (GPU) memory during the run.
        public var peakMLXBytes = 0
        public var vertices = 0
        public var faces = 0
    }
    public private(set) var lastRunStats = RunStats()
    /// Error from the most recent single-view `generate(image:)` that returned nil because of a
    /// failure (not cancellation); cleared at the start of each run.
    public private(set) var lastError: Error?

    /// Full on-device pipeline: photo -> watertight mesh. For a multi-view checkpoint a single
    /// image is conditioned as the front view (exactly what the official MV pipeline does with
    /// `{"front": image}`). `isCancelled` is polled per view / denoise step / stage boundary.
    public func generate(image: CGImage, steps: Int? = nil, guidance: Float = 5.0,
                         seed: UInt64 = 0, resolution: Int = 256, octree: Bool = true,
                         isCancelled: () -> Bool = { false },
                         onPreview: ((Mesh) -> Void)? = nil,
                         onProgress: ((Progress) -> Void)? = nil) -> Mesh? {
        let steps = steps ?? defaultSteps
        lastError = nil
        if isMultiView {
            do {
                return try generate(views: [ViewImage(slot: .front, image: image)], steps: steps,
                                    guidance: guidance, seed: seed, resolution: resolution, octree: octree,
                                    isCancelled: isCancelled, onPreview: onPreview, onProgress: onProgress)
            } catch { lastError = error; return nil }
        }
        let t0 = Date()
        MLX.Memory.peakMemory = 0
        guard let pix = Preprocess.dinoPixels(cgImage: image) else { return nil }
        if isCancelled() { return nil }
        onProgress?(.init(stage: "Conditioning image", fraction: 0.05))
        // Turbo/distilled models embed guidance and skip CFG → conditional embedding only.
        let encoded: (cond: MLXArray, tokens: Int)?
        do { encoded = try encodeSingle(pix) } catch { lastError = error; releaseConditionerIfLowMemory(); return nil }
        releaseConditionerIfLowMemory()            // the encoder reference died with encodeSingle
        guard let (cond, tokens) = encoded else { return nil }
        var stats = RunStats(views: 1, condTokens: tokens,
                             conditioningSeconds: -t0.timeIntervalSinceNow)
        return run(cond: cond, stats: &stats, t0: t0, steps: steps, guidance: guidance, seed: seed,
                   resolution: resolution, octree: octree, isCancelled: isCancelled,
                   onPreview: onPreview, onProgress: onProgress)
    }

    /// Multi-view pipeline (Hunyuan3D-2mv): 1–4 views tagged front/left/back/right.
    /// Views are preprocessed + encoded one at a time (sequential, low peak memory), then their
    /// view-embedded tokens are concatenated and fed to the unchanged DiT.
    /// Throws for invalid input (no views, duplicates, unreadable image, single-view checkpoint);
    /// returns nil on cancellation.
    public func generate(views: [ViewImage], steps: Int? = nil, guidance: Float = 5.0,
                         seed: UInt64 = 0, resolution: Int = 256, octree: Bool = true,
                         isCancelled: () -> Bool = { false },
                         onPreview: ((Mesh) -> Void)? = nil,
                         onProgress: ((Progress) -> Void)? = nil) throws -> Mesh? {
        guard isMultiView else { throw MultiViewError.notMultiViewModel }
        guard !views.isEmpty else { throw MultiViewError.noViews }
        var seen = Set<ViewSlot>()                 // validate before (re)loading the encoder
        for v in views where !seen.insert(v.slot).inserted { throw MultiViewError.duplicateView(v.slot) }
        let steps = steps ?? defaultSteps
        // Low-memory mode frees the encoder on every exit (cancel and errors included).
        defer { releaseConditionerIfLowMemory() }
        let t0 = Date()
        MLX.Memory.peakMemory = 0
        var pixels: [(slot: ViewSlot, pixels: MLXArray)] = []
        for v in views {
            guard let p = Preprocess.dinoPixels(cgImage: v.image) else { throw MultiViewError.unreadableView(v.slot) }
            pixels.append((v.slot, p))
        }
        onProgress?(.init(stage: "Conditioning \(views.count) view\(views.count == 1 ? "" : "s")", fraction: 0.05))
        guard let embed = try conditioner().encodeViews(pixels, isCancelled: isCancelled) else { return nil }
        pixels.removeAll()
        // CFG variants (non-turbo 2mv) pair the conditional tokens with an all-zero unconditional
        // embedding of the same length (num_patches * len(view_idxs)).
        let cond = dit.guidanceEmbed ? embed : concatenated([embed, MLXArray.zeros(embed.shape, dtype: embed.dtype)], axis: 0)
        eval(cond)
        releaseConditionerIfLowMemory()
        if isCancelled() { return nil }
        var stats = RunStats(views: views.count, condTokens: embed.dim(1),
                             conditioningSeconds: -t0.timeIntervalSinceNow)
        return run(cond: cond, stats: &stats, t0: t0, steps: steps, guidance: guidance, seed: seed,
                   resolution: resolution, octree: octree, isCancelled: isCancelled,
                   onPreview: onPreview, onProgress: onProgress)
    }

    /// Encode views to the conditioning tensor only (used by parity tooling).
    public func encodeViews(_ views: [ViewImage]) throws -> MLXArray? {
        var pixels: [(slot: ViewSlot, pixels: MLXArray)] = []
        for v in views {
            guard let p = Preprocess.dinoPixels(cgImage: v.image) else { throw MultiViewError.unreadableView(v.slot) }
            pixels.append((v.slot, p))
        }
        return try conditioner().encodeViews(pixels)
    }

    /// Single-image conditioning in its own scope, so no strong DINO reference outlives it
    /// (low-memory mode then really frees the encoder before denoising).
    private func encodeSingle(_ pix: MLXArray) throws -> (cond: MLXArray, tokens: Int)? {
        let enc = try conditioner()
        let embed = enc(pix)
        // Turbo/distilled models embed guidance and skip CFG → conditional embedding only.
        let cond = dit.guidanceEmbed ? embed : concatenated([embed, enc.unconditional(1)], axis: 0)
        eval(cond)
        return (cond, embed.dim(1))
    }

    private func releaseConditionerIfLowMemory() {
        guard lowMemory else { return }
        _dino = nil
        MLX.Memory.clearCache()
    }

    // swiftlint:disable:next function_parameter_count
    private func run(cond: MLXArray, stats: inout RunStats, t0: Date, steps: Int, guidance: Float,
                     seed: UInt64, resolution: Int, octree: Bool, isCancelled: () -> Bool,
                     onPreview: ((Mesh) -> Void)?, onProgress: ((Progress) -> Void)?) -> Mesh? {
        if isCancelled() { return nil }
        let pipe = Pipeline(dit: dit, vae: vae)
        let noise = Sampler.noise(numLatents: numLatents, seed: seed)
        let sigmas = usesConsistencyScheduler ? Sampler.consistencySigmas(steps, pcmTimesteps: pcmTimesteps)
                                              : Sampler.flowMatchSigmas(steps)
        // Decode a coarse preview from the in-progress latent at a few steps (a meshable
        // surface emerges partway through denoising; earlier steps are skipped when empty).
        let previewSteps: Set<Int> = onPreview == nil ? []
            : Set([0.4, 0.55, 0.7, 0.85].map { Int((Float(steps) * Float($0)).rounded()) })
        let tDen = Date()
        let lat = pipe.denoise(cond: cond, noise: noise, sigmas: sigmas, guidance: guidance,
                               guidanceEmbed: dit.guidanceEmbed, isCancelled: isCancelled) { i, n, curLat in
            onProgress?(.init(stage: "Denoising (\(i)/\(n))", fraction: 0.1 + 0.6 * Float(i) / Float(n)))
            if previewSteps.contains(i), let onPreview {
                let g = pipe.gridSDFOctree(latents: curLat, resolution: 48)
                let m = MarchingCubes.extract(grid: g, level: 0.0)
                MLX.Memory.clearCache()
                if !m.vertices.isEmpty && !m.faces.isEmpty { onPreview(m) }
            }
        }
        eval(lat); MLX.Memory.clearCache()        // release the denoise buffers before decode
        stats.denoiseSeconds = -tDen.timeIntervalSinceNow
        if isCancelled() { return nil }

        onProgress?(.init(stage: "Decoding shape", fraction: 0.72))
        let tDec = Date()
        let grid = octree ? pipe.gridSDFOctree(latents: lat, resolution: resolution,
                                               numChunks: lowMemory ? 4000 : 8000,
                                               isCancelled: isCancelled)
                          : pipe.gridSDF(latents: lat, resolution: resolution, isCancelled: isCancelled)
        eval(grid); MLX.Memory.clearCache()       // release decode buffers before marching cubes
        stats.decodeSeconds = -tDec.timeIntervalSinceNow
        if isCancelled() { return nil }

        onProgress?(.init(stage: "Building mesh", fraction: 0.9))
        let tMesh = Date()
        let mesh = MarchingCubes.extract(grid: grid, level: 0.0)
        stats.meshSeconds = -tMesh.timeIntervalSinceNow
        stats.totalSeconds = -t0.timeIntervalSinceNow
        stats.peakMLXBytes = MLX.Memory.peakMemory
        stats.vertices = mesh.vertices.count
        stats.faces = mesh.faces.count
        lastRunStats = stats
        onProgress?(.init(stage: "Done", fraction: 1.0))
        return mesh
    }

    /// Generate and write a `.glb`; returns vertex/face counts.
    @discardableResult
    public func generateGLB(image: CGImage, to url: URL, steps: Int = 30, guidance: Float = 5.0,
                            seed: UInt64 = 0, resolution: Int = 256, octree: Bool = true,
                            onProgress: ((Progress) -> Void)? = nil) throws -> (verts: Int, faces: Int) {
        guard let mesh = generate(image: image, steps: steps, guidance: guidance, seed: seed,
                                  resolution: resolution, octree: octree, onProgress: onProgress) else {
            throw NSError(domain: "Hy3DMLX", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "image preprocessing failed"])
        }
        try GLB.write(mesh, to: url)
        return (mesh.vertices.count, mesh.faces.count)
    }
}
