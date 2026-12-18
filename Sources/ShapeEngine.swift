import Foundation
import CoreGraphics
import ImageIO
import simd
import MLX
import Hy3DMLX

/// A cancellable handle to an in-flight generation.
protocol CancellableRun: AnyObject {
    func cancel()
}

/// Result of a generation (shape or paint).
enum GenerationOutcome {
    case success
    case failure(String)
}

/// Engine-measured numbers of a finished shape run (shown in the UI, recorded per version).
struct ShapeRunReport: Sendable {
    var totalSeconds: Double
    var peakMLXBytes: Int
    var lowMemory: Bool
    var views: Int
}

/// In-process MLX shape generation — the native-Swift replacement for the Python
/// shape worker. Loads a `ShapeGenerator` (the vendored Hy3DMLX pipeline) once and
/// keeps it resident across runs; all heavy work runs off the main thread on a
/// serial queue (which also makes the weight cache access race-free).
final class ShapeEngine {
    private let queue = DispatchQueue(label: "com.zimeng.Modelr.shape", qos: .userInitiated)
    private var cachedKey: String?
    private var cachedGen: ShapeGenerator?

    /// Cooperative cancellation token. `ShapeGenerator.generate` polls `cancelled`
    /// per denoise step and at each stage boundary, so a cancel stops work promptly
    /// (no orphaned GPU compute).
    final class Run: CancellableRun {
        private let lock = NSLock()
        private var _cancelled = false
        private var _memoryPressure = false
        var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
        /// The run was stopped by the system memory-pressure watcher (reported as a failure
        /// with guidance, not as a user cancel).
        var stoppedForMemory: Bool { lock.lock(); defer { lock.unlock() }; return _memoryPressure }
        func cancel() { lock.lock(); _cancelled = true; lock.unlock() }
        func cancelForMemoryPressure() { lock.lock(); _cancelled = true; _memoryPressure = true; lock.unlock() }
    }

    static let memoryPressureMessage =
        "macOS reported critical memory pressure, so the run was stopped before the system had to kill Modelr. "
        + "Close other apps, or turn on Low-memory mode / 8-bit weights in the shape settings, then retry."

    /// Mirrors the old `GenerationService.run` contract: callbacks may arrive on a
    /// background queue; the caller hops to the main actor.
    @discardableResult
    /// Low-memory decision: explicit setting wins; when the same weights + quantization
    /// are already resident, keep the loaded mode (the resident model would otherwise
    /// make available memory look low and force a reload); else automatic when the
    /// estimated need of this run exceeds what macOS can hand out right now.
    static func resolveLowMemory(_ setting: Bool?, weightsURL: URL, quantize: Int, views: Int,
                                 resolution: Int = 256, residentLowMemory: Bool? = nil) -> Bool {
        if let setting { return setting }
        if let residentLowMemory { return residentLowMemory }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: weightsURL.path)[.size] as? UInt64) ?? 5_000_000_000
        let need = MemoryBudget.estimateShapeRunBytes(checkpointBytes: bytes, quantize: quantize,
                                                      views: views, lowMemory: false,
                                                      cfg: ShapeGenerator.checkpointUsesCFG(weightsURL),
                                                      resolution: resolution)
        return need > MemoryBudget.availableBytes()
    }

    private static func cancellationOutcome(_ run: Run) -> GenerationOutcome {
        .failure(run.stoppedForMemory ? memoryPressureMessage : "Cancelled")
    }

    struct Request {
        var imageURL: URL
        /// Multi-view conditioning (side, image); empty = single image.
        var views: [(side: ViewSide, url: URL)] = []
        var output: URL
        var weightsURL: URL
        var quantize: Int
        var steps: Int
        var guidance: Float
        var resolution: Int
        var seed: UInt64
        var lowMemory: Bool?
    }

    @discardableResult
    func generate(_ req: Request,
                  onProgress: @escaping (String, String?, Double?) -> Void,
                  onPreview: @escaping (URL) -> Void,
                  onReport: @escaping (ShapeRunReport) -> Void = { _ in },
                  onFinish: @escaping (GenerationOutcome) -> Void) -> Run {
        let run = Run()
        queue.async { [weak self] in
            guard let self else { return }
            if run.cancelled { onFinish(.failure("Cancelled")); return }
            var views: [ViewImage] = []
            for v in req.views {
                guard let cg = Self.loadCGImage(v.url) else {
                    onFinish(.failure("Couldn't read the \(v.side.rawValue) view.")); return
                }
                views.append(ViewImage(slot: ViewSlot(rawValue: v.side.index)!, image: cg))
            }
            guard let cg = Self.loadCGImage(req.imageURL) else {
                onFinish(.failure("Couldn't read the input image.")); return
            }
            let cachedPrefix = "\(req.weightsURL.path)#\(req.quantize)#"
            let residentLowMemory: Bool? = {
                guard self.cachedGen != nil, let key = self.cachedKey else { return nil }
                if key == cachedPrefix + "true" { return true }
                if key == cachedPrefix + "false" { return false }
                return nil
            }()
            let lowMemory = Self.resolveLowMemory(req.lowMemory, weightsURL: req.weightsURL,
                                                  quantize: req.quantize, views: max(views.count, 1),
                                                  resolution: req.resolution,
                                                  residentLowMemory: residentLowMemory)
            // Stop cleanly under critical memory pressure instead of being jetsam-killed.
            let watcher = MemoryPressureWatcher(onCritical: { run.cancelForMemoryPressure() })
            defer { _ = watcher }

            // Reuse the resident model when the weights + quantization + memory mode match.
            let key = "\(req.weightsURL.path)#\(req.quantize)#\(lowMemory)"
            let gen: ShapeGenerator
            if self.cachedKey == key, let g = self.cachedGen {
                gen = g
            } else {
                onProgress(lowMemory ? "Loading model (low-memory)…" : "Loading model…", nil, nil)
                self.cachedKey = nil
                self.cachedGen = nil                 // free the previous model before loading a new one
                MLX.GPU.clearCache()
                do {
                    gen = try ShapeGenerator(weightsURL: req.weightsURL, quantize: req.quantize, lowMemory: lowMemory)
                } catch {
                    onFinish(.failure("Couldn't load the model: \(error.localizedDescription)"))
                    return
                }
                self.cachedKey = key
                self.cachedGen = gen
            }
            if !views.isEmpty && !gen.isMultiView {
                onFinish(.failure("The selected model can't use multiple views. Choose the Multi-view model.")); return
            }
            if run.cancelled { onFinish(Self.cancellationOutcome(run)); return }

            let dir = req.output.deletingLastPathComponent()
            var previewIdx = 0
            let preview: (Mesh) -> Void = { m in
                let u = dir.appendingPathComponent("preview_\(previewIdx).mesh")
                previewIdx += 1
                try? ShapeMeshWriter.writeMesh(m, to: u)
                onPreview(u)
            }
            let progress: (ShapeGenerator.Progress) -> Void = { p in onProgress(p.stage, nil, Double(p.fraction)) }
            let mesh: Mesh?
            if views.isEmpty {
                mesh = gen.generate(image: cg, steps: req.steps, guidance: req.guidance, seed: req.seed,
                                    resolution: req.resolution, octree: true,
                                    isCancelled: { run.cancelled }, onPreview: preview, onProgress: progress)
            } else {
                do {
                    mesh = try gen.generate(views: views, steps: req.steps, guidance: req.guidance, seed: req.seed,
                                            resolution: req.resolution, octree: true,
                                            isCancelled: { run.cancelled }, onPreview: preview, onProgress: progress)
                } catch {
                    onFinish(.failure(error.localizedDescription)); return
                }
            }

            if run.cancelled {
                MLX.GPU.clearCache()
                onFinish(Self.cancellationOutcome(run)); return
            }
            let st = gen.lastRunStats
            onReport(ShapeRunReport(totalSeconds: st.totalSeconds, peakMLXBytes: st.peakMLXBytes,
                                    lowMemory: lowMemory, views: max(views.count, 1)))
            let output = req.output
            guard let mesh, !mesh.vertices.isEmpty, !mesh.faces.isEmpty else {
                onFinish(.failure("The model didn't produce a mesh. Check that every view shows the whole object on a clean background."))
                return
            }
            do {
                try ShapeMeshWriter.writeMesh(mesh, to: output)
                // A late cancel or memory-pressure signal after the mesh is on disk must
                // not throw away a finished result.
                onFinish(.success)
            } catch {
                onFinish(.failure("Couldn't write the mesh: \(error.localizedDescription)"))
            }
        }
        return run
    }

    /// Drop the resident model and free GPU buffers. Called when the paint engine
    /// starts, so shape + paint weights aren't both resident on a constrained machine.
    func evict() {
        queue.async {
            self.cachedKey = nil
            self.cachedGen = nil
            MLX.GPU.clearCache()
        }
    }

    /// Eviction the EngineArbiter can await: returns only after the resident
    /// model has actually been dropped on the engine queue, making the
    /// evict-then-load handoff deterministic (no cross-queue overlap).
    func evictAndWait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async {
                self.cachedKey = nil
                self.cachedGen = nil
                MLX.GPU.clearCache()
                cont.resume()
            }
        }
    }

    private static func loadCGImage(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}

/// Serializes a Hy3DMLX `Mesh` (positions + faces) into Modelr's `.mesh` binary
/// (`[i32 nV][i32 nF][f32 verts][f32 normals][i32 faces]`), computing area-weighted
/// vertex normals the marching-cubes output doesn't carry.
enum ShapeMeshWriter {
    static func writeMesh(_ mesh: Mesh, to url: URL) throws {
        let verts = mesh.vertices
        let faces = mesh.faces
        let n = verts.count, m = faces.count
        guard n > 0, m > 0 else {
            throw NSError(domain: "ShapeMeshWriter", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "empty mesh"])
        }

        var normals = [SIMD3<Float>](repeating: .zero, count: n)
        for f in faces {
            let i0 = Int(f.0), i1 = Int(f.1), i2 = Int(f.2)
            let fn = simd_cross(verts[i1] - verts[i0], verts[i2] - verts[i0])   // area-weighted
            normals[i0] += fn; normals[i1] += fn; normals[i2] += fn
        }

        var data = Data()
        data.reserveCapacity(8 + n * 24 + m * 12)
        appendI32(&data, Int32(n)); appendI32(&data, Int32(m))
        for v in verts { appendF(&data, v.x); appendF(&data, v.y); appendF(&data, v.z) }
        for nrm in normals {
            let len = simd_length(nrm)
            let u = len > 1e-12 ? nrm / len : SIMD3<Float>(0, 0, 1)
            appendF(&data, u.x); appendF(&data, u.y); appendF(&data, u.z)
        }
        for f in faces { appendU32(&data, f.0); appendU32(&data, f.1); appendU32(&data, f.2) }
        try data.write(to: url)
    }

    private static func appendF(_ d: inout Data, _ v: Float) {
        var x = v.bitPattern.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
    }
    private static func appendI32(_ d: inout Data, _ v: Int32) {
        var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
    }
    private static func appendU32(_ d: inout Data, _ v: UInt32) {
        var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
    }
}
