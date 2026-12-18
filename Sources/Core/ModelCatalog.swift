import Foundation

/// The installable models (DESIGN.md §2): four core slots + the multi-view shape model.
enum ModelID: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case shapeSmall = "shape-small"
    case shapeLarge = "shape-large"
    /// Hunyuan3D-2mv turbo (1.1B distilled): 1–4 tagged reference views.
    case shapeMultiview = "shape-mv"
    /// Hunyuan3D-2mv fast (guidance-distilled, flow-match, ~30 steps).
    case shapeMultiviewFast = "shape-mv-fast"
    /// Hunyuan3D-2mv standard (classifier-free guidance, flow-match, ~30 steps).
    case shapeMultiviewStandard = "shape-mv-std"
    case paintSmall = "paint-small"
    case paintLarge = "paint-large"

    var id: String { rawValue }

    /// Directory name under `Application Support/Modelr/models/` (§2.3).
    var slug: String { rawValue }

    var kind: EngineKind {
        switch self {
        case .shapeSmall, .shapeLarge, .shapeMultiview, .shapeMultiviewFast, .shapeMultiviewStandard: return .shape
        case .paintSmall, .paintLarge: return .paint
        }
    }
}

/// One file in a model's weight bundle. Download correctness = size + sha256 match.
struct CatalogFile: Hashable, Sendable {
    /// Path relative to both the HF repo root and the local install dir.
    let path: String
    let bytes: Int64
    let sha256: String
}

struct CatalogModel: Sendable {
    let id: ModelID
    let displayName: String
    let detail: String
    /// HuggingFace repo id (owned/curated — byte layout is a contract we control).
    let repo: String
    /// Pinned revision; nil resolves to `main` until the upload pins a commit.
    let revision: String?
    let files: [CatalogFile]
    /// Subfolder inside the HF repo that holds `files` (official multi-model repos such as
    /// tencent/Hunyuan3D-2mv); the local install dir mirrors only the subfolder's contents.
    var remoteSubfolder: String? = nil

    var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }

    /// Resolve the download URL for one file.
    func remoteURL(for file: CatalogFile) -> URL {
        let rev = revision ?? "main"
        let path = remoteSubfolder.map { "\($0)/\(file.path)" } ?? file.path
        return URL(string: "https://huggingface.co/\(repo)/resolve/\(rev)/\(path)?download=true")!
    }
}

/// Static, baked manifest (DESIGN.md §2.2): repo ids and file-level byte sizes +
/// sha256 digests for every model. No runtime manifest fetch.
///
/// REGENERATION: the constants below are generated from `model_manifest.json`
/// at the repo root (produced at HF upload time from the staged bundles).
/// To regenerate after re-uploading weights, run:
///
///     swift scripts/gen_catalog.swift model_manifest.json
///
/// and replace the `generated` array below with its output. Models served straight from
/// upstream repos (not from the generated manifest) live in `handMaintained`.
enum ModelCatalog {
    /// Every model, in `ModelID.allCases` order (the model manager's row order).
    static let all: [CatalogModel] = (generated + handMaintained).sorted {
        ModelID.allCases.firstIndex(of: $0.id)! < ModelID.allCases.firstIndex(of: $1.id)!
    }

    static let handMaintained: [CatalogModel] = [
        // The official Tencent checkpoint, used as-is: fp16 safetensors with the same tensor
        // names/shapes as 2.0-turbo (verified by parity/inspect_mv_checkpoint.py), so no MLX
        // conversion is needed. Sizes + sha256 are the HF LFS digests at the pinned commit.
        CatalogModel(
            id: .shapeMultiview,
            displayName: "Shape · Multi-view Turbo",
            detail: "Hunyuan3D 2mv turbo · 1.1B distilled · 1–4 reference views",
            repo: "tencent/Hunyuan3D-2mv",
            revision: "3a761b539b29fe4ff64714813aa9560fd66f5de0",
            files: [
                CatalogFile(path: "config.yaml", bytes: 1_667,
                            sha256: "4d9d7b21dd0669efd0a8da6024ecce28619b45a4ca5f3ea1394a54b3d38698f5"),
                CatalogFile(path: "model.fp16.safetensors", bytes: 4_930_777_530,
                            sha256: "172d7a989b99f66af760da0080d8c6f6350c72609536cf0c55b87a4afa574e45"),
            ],
            remoteSubfolder: "hunyuan3d-dit-v2-mv-turbo"),
        CatalogModel(
            id: .shapeMultiviewFast,
            displayName: "Shape · Multi-view Fast",
            detail: "Hunyuan3D 2mv fast · 1.1B guidance-distilled · 1–4 reference views",
            repo: "tencent/Hunyuan3D-2mv",
            revision: "3a761b539b29fe4ff64714813aa9560fd66f5de0",
            files: [
                CatalogFile(path: "config.yaml", bytes: 1_633,
                            sha256: "a5f28c29683df9587be1c83b498b4a8f128f74b9da22305b31e75c1392787cd3"),
                CatalogFile(path: "model.fp16.safetensors", bytes: 4_930_777_530,
                            sha256: "dcd6e2716ff13f2de1e4480bcfe779f330f6494af6f1bedbd4f1e503f198e785"),
            ],
            remoteSubfolder: "hunyuan3d-dit-v2-mv-fast"),
        CatalogModel(
            id: .shapeMultiviewStandard,
            displayName: "Shape · Multi-view Standard",
            detail: "Hunyuan3D 2mv · 1.1B with full guidance (CFG) · slowest",
            repo: "tencent/Hunyuan3D-2mv",
            revision: "3a761b539b29fe4ff64714813aa9560fd66f5de0",
            files: [
                CatalogFile(path: "config.yaml", bytes: 1_608,
                            sha256: "315fd5bf601d1d103130b9fda202f1bd28eda495e68ed1621bc823d5519c5e5b"),
                CatalogFile(path: "model.fp16.safetensors", bytes: 4_928_151_562,
                            sha256: "d36f5881bcdc56726b73e517cd444c13c60732431622da7268145355c8d38e9c"),
            ],
            remoteSubfolder: "hunyuan3d-dit-v2-mv"),
    ]

    static let generated: [CatalogModel] = [
        CatalogModel(
            id: .shapeSmall,
            displayName: "Shape · Small",
            detail: "Hunyuan3D 2mini · 0.6B · ~5 s per shape",
            repo: "zimengxiong/hunyuan3d-mlx-shape-small",
            revision: "b7536809d38ad13fe6a9b7769a41fd5d42e520df",
            files: [
                CatalogFile(path: "config.yaml", bytes: 1_628,
                            sha256: "cabcba7f6115752c8fe5b370e12bf714936f70377a8a80f151872f76c2d64609"),
                CatalogFile(path: "model.fp16.safetensors", bytes: 3_819_958_234,
                            sha256: "3cc66f3bea33e4062b7dbc875ffe1d70c4888914aec3e91b60f94e9bd01b522b"),
            ]),
        CatalogModel(
            id: .shapeLarge,
            displayName: "Shape · Large",
            detail: "Hunyuan3D 2.0 turbo · 1.1B distilled · ~17 s per shape",
            repo: "zimengxiong/hunyuan3d-mlx-shape-large",
            revision: "5ad04593521ff80875ac007ef8185209368f18bc",
            files: [
                CatalogFile(path: "config.yaml", bytes: 1_663,
                            sha256: "4712421fe32d57c678be3be2b608acdb8871985f0b81646a883d136abc63feb7"),
                CatalogFile(path: "model.fp16.safetensors", bytes: 4_930_777_530,
                            sha256: "5ee5a81e4df08a1c65b79910bf5b145a90376e526794f4607a4d5d068d62f269"),
            ]),
        CatalogModel(
            id: .paintSmall,
            displayName: "Paint · Small",
            detail: "Color texture (SD2.1) · 2048 atlas",
            repo: "zimengxiong/hunyuan3d-mlx-paint-small",
            revision: "29bab9dbf2a4a4f9c6988a41b0e891156a517a23",
            files: [
                CatalogFile(path: "realesrgan/rrdbnet_mlx.safetensors", bytes: 66_857_885,
                            sha256: "67fbfb07607e3457154dddf9d29dfa6c65f393c2c531af700ae4370499c978ff"),
                CatalogFile(path: "unet/config.json", bytes: 911,
                            sha256: "ce0c6d379e3b1d3e1f79338de70c80a1e36f17a6372439a8249b6fb0dfa1b608"),
                CatalogFile(path: "unet/diffusion_pytorch_model.safetensors", bytes: 3_662_636_472,
                            sha256: "1c5ce434ba976b30bbb51a080917ecd39f8d8761691887b5df3be765ef4bd9e9"),
                CatalogFile(path: "vae/config.json", bytes: 553,
                            sha256: "424117cb534ce03497c41305ed868980123917b2b6abba4bbaa615e968772903"),
                CatalogFile(path: "vae/diffusion_pytorch_model.safetensors", bytes: 167_335_310,
                            sha256: "abcec86e499e1ce9f05d1630725d386dc533b61fe0947ab034f07f89042e7a61"),
            ]),
        CatalogModel(
            id: .paintLarge,
            displayName: "Paint · Large",
            detail: "PBR texture (albedo + metallic-roughness) · 4096 atlas",
            repo: "zimengxiong/hunyuan3d-mlx-paint-large",
            revision: "b56e8b86b4d1e62b0bb3bbef7e2070d6ec22620e",
            files: [
                CatalogFile(path: "dinov2/config.json", bytes: 548,
                            sha256: "15d2e68b709674c0eb9bb5cc8b73e57ebe9a169a425bef224f46ae10053806a2"),
                CatalogFile(path: "dinov2/model.safetensors", bytes: 4_546_005_432,
                            sha256: "917d3c470db999d32a312f8542149be91c7cbac61ee8fb4b67ae3d82b79ce21f"),
                CatalogFile(path: "dinov2/preprocessor_config.json", bytes: 436,
                            sha256: "14e780d86fa1861f8751f868d7f45425b5feb55c38ca26f152ca5097ab30f828"),
                CatalogFile(path: "realesrgan/rrdbnet_mlx.safetensors", bytes: 66_857_885,
                            sha256: "67fbfb07607e3457154dddf9d29dfa6c65f393c2c531af700ae4370499c978ff"),
                CatalogFile(path: "scheduler/scheduler_config.json", bytes: 387,
                            sha256: "9a6a7268e4d7c1bc5000450927070e338dc57a51f4530078627c88f5828e792d"),
                CatalogFile(path: "unet/config.json", bytes: 911,
                            sha256: "ce0c6d379e3b1d3e1f79338de70c80a1e36f17a6372439a8249b6fb0dfa1b608"),
                CatalogFile(path: "unet/diffusion_pytorch_model.safetensors", bytes: 3_924_737_160,
                            sha256: "7b5bbe5ce5e40b816e55e0d0e3b8236759bdbd8b4cbaa90d497b3278fa68f10c"),
                CatalogFile(path: "vae/config.json", bytes: 553,
                            sha256: "424117cb534ce03497c41305ed868980123917b2b6abba4bbaa615e968772903"),
                CatalogFile(path: "vae/diffusion_pytorch_model.safetensors", bytes: 167_335_310,
                            sha256: "abcec86e499e1ce9f05d1630725d386dc533b61fe0947ab034f07f89042e7a61"),
            ]),
    ]

    /// Existing on-disk copies of a catalog file that a download can reuse (size-checked by the
    /// caller, hash-verified afterwards): the default Modelr slot when `$MODELR_DATA_DIR` points
    /// elsewhere, the Hugging Face hub cache for official repos, and `$MODELR_WEIGHTS_SEARCH` (colon-separated
    /// dirs holding `<slug>/<file>` or `<file>`). Never modifies the sources (hard link or copy).
    static func localCandidates(_ id: ModelID, _ file: CatalogFile) -> [URL] {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var out: [URL] = []
        let shared = support.appendingPathComponent("\(AppPaths.dataDirName)/models/\(id.slug)/\(file.path)")
        if shared.standardizedFileURL.path != AppPaths.root.appendingPathComponent("models/\(id.slug)/\(file.path)").standardizedFileURL.path {
            out.append(shared)
        }
        let m = model(id)
        let hub = fm.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub")
        if let snapshot = pinnedHubCandidate(repo: m.repo, revision: m.revision,
                                             subfolder: m.remoteSubfolder, filePath: file.path,
                                             hubRoot: hub) {
            out.append(snapshot)
        }
        for dir in (ProcessInfo.processInfo.environment["MODELR_WEIGHTS_SEARCH"] ?? "").split(separator: ":") {
            let d = URL(fileURLWithPath: String(dir), isDirectory: true)
            out.append(d.appendingPathComponent("\(id.slug)/\(file.path)"))
            out.append(d.appendingPathComponent(file.path))
        }
        return out
    }

    /// The Hugging Face hub cache candidate for one catalog file, restricted to the
    /// snapshot folder whose name equals the pinned revision (other revisions may hold
    /// different bytes). Nil when the catalog entry is not pinned.
    static func pinnedHubCandidate(repo: String, revision: String?, subfolder: String?,
                                   filePath: String, hubRoot: URL) -> URL? {
        guard let revision, !revision.isEmpty else { return nil }
        let repoDir = "models--\(repo.replacingOccurrences(of: "/", with: "--"))"
        let snap = hubRoot.appendingPathComponent(repoDir, isDirectory: true)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
        let base = subfolder.map { snap.appendingPathComponent($0, isDirectory: true) } ?? snap
        return base.appendingPathComponent(filePath).resolvingSymlinksInPath()
    }

    static func model(_ id: ModelID) -> CatalogModel {
        all.first { $0.id == id }!
    }

    // MARK: onboarding bundles (§4.2)

    /// Fast start: small pair (~7.7 GB).
    static let fastStart: Set<ModelID> = [.shapeSmall, .paintSmall]
    /// Best quality: large pair (~13.6 GB).
    static let bestQuality: Set<ModelID> = [.shapeLarge, .paintLarge]
    /// Everything (~21.3 GB): the four core slots. The multi-view model is an optional extra
    /// installed from Settings → Models (or on first use of Multi View / Image Sheet).
    static let everything: Set<ModelID> = [.shapeSmall, .shapeLarge, .paintSmall, .paintLarge]

    static func totalBytes(of models: Set<ModelID>) -> Int64 {
        models.reduce(0) { $0 + model($1).totalBytes }
    }
}
