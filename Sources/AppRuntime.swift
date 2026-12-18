import Foundation
import Observation

/// The impure shell around the pure core: owns AppState, feeds every event
/// through AppReducer, and executes the returned effects against the real world
/// (ProjectStore files, DownloadManager network, EngineArbiter + engines).
/// Views observe this object; all UI intents come through `dispatch` or the
/// convenience methods below.
@MainActor
@Observable
final class AppRuntime {
    private(set) var state = AppState()
    let store: ProjectStore

    /// Latest streamed preview mesh per project (shape denoise). Transient view
    /// data, token-guarded against stale engine callbacks.
    private(set) var shapePreviews: [Project.ID: URL] = [:]
    /// Latest streamed multiview grid per project (paint denoise).
    private(set) var paintViewPreviews: [Project.ID: URL] = [:]
    /// Bumped when generation is requested without weights — the UI routes to
    /// Settings → Models (§4.9 weightsMissing: never a bare error).
    private(set) var modelManagerSignal = 0

    /// What the most recent run per project was configured with (recorded at staging,
    /// kept after failure) — feeds the failure-details popover (§4.9 engineFailed).
    struct RunDetails: Equatable {
        var model: String
        var seed: UInt64?
    }
    private(set) var lastShapeRunDetails: [Project.ID: RunDetails] = [:]
    /// When the current shape run was staged (drives the elapsed-time readout).
    private(set) var shapeStartedAt: [Project.ID: Date] = [:]
    /// Engine report of the last finished shape run (time, peak memory, low-memory mode).
    private(set) var lastShapeReport: [Project.ID: ShapeRunReport] = [:]
    private(set) var lastPaintRunDetails: [Project.ID: RunDetails] = [:]

    @ObservationIgnored private let shapeEngine = ShapeEngine()
    @ObservationIgnored private let paintEngine = PaintEngine()
    @ObservationIgnored private let arbiter: EngineArbiter
    @ObservationIgnored private var downloads: DownloadManager!
    @ObservationIgnored private let bridge = EventBridge()

    @ObservationIgnored private var stagedShapes: [Project.ID: (token: UInt64, run: ProjectStore.StagedShapeRun)] = [:]
    @ObservationIgnored private var stagedPaints: [Project.ID: (token: UInt64, run: ProjectStore.StagedPaintRun)] = [:]
    @ObservationIgnored private var engineRuns: [JobKey: any CancellableRun] = [:]

    @ObservationIgnored private var eventQueue: [AppEvent] = []
    @ObservationIgnored private var draining = false
    @ObservationIgnored private var booted = false

    private static let onboardingKey = "onboardingComplete"
    private static let intentsKey = "installIntents"

    init(store: ProjectStore? = nil) {
        self.store = store ?? ProjectStore()
        let shape = shapeEngine
        let paint = paintEngine
        arbiter = EngineArbiter(evictors: [
            .shape: { await shape.evictAndWait() },
            .paint: { await paint.evictAndWait() },
        ])
        downloads = DownloadManager(
            configuration: .init(rootDir: ModelStore.modelsRoot,
                                 localSources: { ModelCatalog.localCandidates($0, $1) }),
            emit: { [bridge] event in bridge.send(event) })
        bridge.runtime = self
    }

    /// Forwards events from background subsystems onto the main actor without
    /// retaining the runtime before it finishes initializing.
    final class EventBridge: @unchecked Sendable {
        weak var runtime: AppRuntime?
        func send(_ event: AppEvent) {
            Task { @MainActor in self.runtime?.dispatch(event) }
        }
    }

    // MARK: - boot (§4.1)

    func bootIfNeeded() {
        guard !booted else { return }
        booted = true
        let downloads = downloads!
        Task.detached(priority: .userInitiated) { [bridge] in
            let legacy = ModelStore.legacyLayoutExists
            let report = Self.scanBootReport(downloads: downloads)
            bridge.send(.bootScanned(legacyLayoutDetected: legacy, report: report))
        }
    }

    private nonisolated static func scanBootReport(downloads: DownloadManager) -> BootReport {
        var report = BootReport()
        report.onboardingComplete = UserDefaults.standard.bool(forKey: onboardingKey)
        let intents = Set((UserDefaults.standard.stringArray(forKey: intentsKey) ?? [])
            .compactMap(ModelID.init(rawValue:)))
        for model in ModelID.allCases {
            if downloads.isInstalledOnDisk(model) {
                report.installed.insert(model)
            } else if intents.contains(model) || downloads.hasPartialData(for: model) {
                report.resumable[model] = downloads.resumableBytes(for: model)
            }
        }
        return report
    }

    // MARK: - dispatch loop

    /// FIFO event processing: effects may synchronously produce follow-up events
    /// (e.g. staging), which queue behind the current reduction instead of
    /// recursing — keeps ordering deterministic.
    func dispatch(_ event: AppEvent) {
        eventQueue.append(event)
        guard !draining else { return }
        draining = true
        while !eventQueue.isEmpty {
            let next = eventQueue.removeFirst()
            let effects = AppReducer.reduce(&state, next)
            for effect in effects { perform(effect) }
        }
        draining = false
    }

    // MARK: - UI conveniences

    func requestGenerate(_ id: Project.ID) {
        guard let project = store.project(id) else { return }
        lastShapeReport[id] = nil
        dispatch(.shapeGenerateRequested(project: id, model: project.resolvedSettings.model.modelID))
    }

    func requestPaint(_ id: Project.ID) {
        guard let project = store.project(id) else { return }
        dispatch(.paintRequested(project: id, model: project.resolvedPaintSettings.model.modelID))
    }

    func cancelShape(_ id: Project.ID) { dispatch(.shapeCancelRequested(project: id)) }
    func cancelPaint(_ id: Project.ID) { dispatch(.paintCancelRequested(project: id)) }

    /// Cancel whatever is legal to cancel, then remove the project + its files.
    func deleteProject(_ id: Project.ID) {
        dispatch(.shapeCancelRequested(project: id))
        dispatch(.paintCancelRequested(project: id))
        shapePreviews[id] = nil
        paintViewPreviews[id] = nil
        lastShapeRunDetails[id] = nil
        lastPaintRunDetails[id] = nil
        shapeStartedAt[id] = nil
        lastShapeReport[id] = nil
        store.delete(id)
    }

    func install(_ model: ModelID) { dispatch(.installRequested(model)) }
    func pauseInstall(_ model: ModelID) { dispatch(.installPauseRequested(model)) }
    func resumeInstall(_ model: ModelID) { dispatch(.installResumeRequested(model)) }
    func removeInstall(_ model: ModelID) { dispatch(.installRemoveRequested(model)) }

    /// Stop a download and discard what was fetched. A running download is paused first; its
    /// files are removed a moment later, once the cancelled transfer has stopped writing.
    /// Only ever touches an unfinished download: never an installed or failed model's files.
    func cancelInstall(_ model: ModelID) {
        switch state.installState(model) {
        case .downloading: break
        case .queued, .paused: dispatch(.installRemoveRequested(model)); return
        default: return
        }
        dispatch(.installPauseRequested(model))
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self, case .paused = self.state.installState(model) else { return }
            self.dispatch(.installRemoveRequested(model))
        }
    }
    func retryInstall(_ model: ModelID) { dispatch(.installRetryRequested(model)) }
    func importWeights(_ model: ModelID, from folder: URL) {
        dispatch(.importWeightsRequested(model, folder: folder))
    }

    func showModelManager() { modelManagerSignal += 1 }

    var shapeJobs: [Project.ID: ShapeJob] { state.shape }
    var paintJobs: [Project.ID: PaintJob] { state.paint }

    // MARK: - effect execution

    private func perform(_ effect: AppEffect) {
        switch effect {
        // boot / persistence
        case .performMigration:
            let downloads = downloads!
            Task.detached(priority: .userInitiated) { [bridge] in
                ModelStore.performLegacyMigration()
                let report = Self.scanBootReport(downloads: downloads)
                bridge.send(.migrationFinished(report: report))
            }

        case .persistOnboardingComplete:
            UserDefaults.standard.set(true, forKey: Self.onboardingKey)

        case .persistInstallIntents(let intents):
            UserDefaults.standard.set(intents.map(\.rawValue).sorted(), forKey: Self.intentsKey)

        // model install
        case .startDownload(let model, let attempt):
            downloads.start(model, attempt: attempt)

        case .pauseDownload(let model):
            downloads.pause(model)

        case .verifyFiles(let model, let attempt):
            downloads.verify(model, attempt: attempt)

        case .removeModelFiles(let model):
            downloads.removeFiles(for: model)

        case .importWeights(let model, let folder):
            downloads.importWeights(for: model, from: folder)

        // shape job
        case .stageShape(let project, let token):
            do {
                let staged = try store.stageShapeRun(for: project)
                stagedShapes[project] = (token, staged)
                shapePreviews[project] = nil
                shapeStartedAt[project] = Date()
                lastShapeRunDetails[project] = RunDetails(model: staged.settings.model.label,
                                                          seed: staged.seed)
                dispatch(.shapeStaged(project: project, token: token, error: nil))
            } catch {
                dispatch(.shapeStaged(project: project, token: token,
                                      error: error.localizedDescription))
            }

        case .startShapeEngine(let project, let token):
            startShapeEngine(project: project, token: token)

        case .commitShape(let project, let token):
            shapeStartedAt[project] = nil
            guard let (stagedToken, staged) = stagedShapes[project], stagedToken == token else {
                dispatch(.shapeCommitFinished(project: project, token: token,
                                              error: "The run's staged files were lost."))
                break
            }
            stagedShapes[project] = nil
            let error = store.commitShapeRun(staged, peakMemoryBytes: lastShapeReport[project]?.peakMLXBytes)
            shapePreviews[project] = nil
            store.clearStreamFiles(for: project)
            dispatch(.shapeCommitFinished(project: project, token: token, error: error))
            // "Paint color" checked: chain the paint run onto a successful shape.
            if error == nil, let p = store.project(project), p.autoPaint,
               state.installState(p.resolvedPaintSettings.model.modelID).isInstalled {
                requestPaint(project)
            }

        case .discardShapeStaging(let project, let token):
            shapeStartedAt[project] = nil
            if let (stagedToken, staged) = stagedShapes[project], stagedToken == token {
                stagedShapes[project] = nil
                store.discardShapeRun(staged)
            }
            shapePreviews[project] = nil
            lastShapeReport[project] = nil
            store.clearStreamFiles(for: project)

        // paint job
        case .stagePaint(let project, let token):
            do {
                let staged = try store.stagePaintRun(for: project)
                stagedPaints[project] = (token, staged)
                paintViewPreviews[project] = nil
                // The resolved paint seed (the initial-noise seed the pipeline runs
                // with) — recorded on the version and shown in the failure details.
                lastPaintRunDetails[project] = RunDetails(model: staged.settings.model.label,
                                                          seed: staged.seed)
                dispatch(.paintStaged(project: project, token: token, error: nil))
            } catch {
                dispatch(.paintStaged(project: project, token: token,
                                      error: error.localizedDescription))
            }

        case .unwrapPaintMesh(let project, let token):
            // §4.5 prep: QEM-decimate the shape mesh to the run's face budget before
            // the engine, whose internal xatlas unwrap + rasterizer cost scales with
            // triangle count (the known #1 perf issue — ~238 s to paint a 240k-vert
            // mesh, dominated by unwrap+raster). On decimation failure the original
            // mesh is painted instead — slow but correct. The pipeline still unwraps
            // internally; this stage owns the face budget + early mesh validation.
            guard let (stagedToken, staged) = stagedPaints[project], stagedToken == token else {
                dispatch(.paintUnwrapFinished(project: project, token: token,
                                              error: "The run's staged files were lost."))
                break
            }
            let src = staged.shapeMesh
            let dst = staged.prepMesh
            let budget = staged.settings.faces
            Task.detached(priority: .userInitiated) { [bridge] in
                let outcome = MeshDecimator.decimateMeshFile(at: src, faceBudget: budget, to: dst)
                let error: String?
                switch outcome {
                case .decimated, .unchanged:
                    error = nil
                case .fallback:
                    // Undecimated fallback (§4.5): scrub any partial prep file so
                    // the engine picks up the original mesh.
                    try? FileManager.default.removeItem(at: dst)
                    error = nil
                case .unreadable(let message):
                    error = message                      // genuinely bad mesh → Failed
                }
                bridge.send(.paintUnwrapFinished(project: project, token: token, error: error))
            }

        case .startPaintEngine(let project, let token):
            startPaintEngine(project: project, token: token)

        case .commitPaint(let project, let token):
            guard let (stagedToken, staged) = stagedPaints[project], stagedToken == token else {
                dispatch(.paintCommitFinished(project: project, token: token,
                                              error: "The run's staged files were lost."))
                break
            }
            stagedPaints[project] = nil
            let error = store.commitPaintRun(staged)
            paintViewPreviews[project] = nil
            store.clearPaintStreamFiles(for: project)
            dispatch(.paintCommitFinished(project: project, token: token, error: error))

        case .discardPaintStaging(let project, let token):
            if let (stagedToken, staged) = stagedPaints[project], stagedToken == token {
                stagedPaints[project] = nil
                store.discardPaintRun(staged)
            }
            paintViewPreviews[project] = nil
            store.clearPaintStreamFiles(for: project)

        // engine arbiter
        case .grantEngine(let key):
            Task { [arbiter, bridge] in
                await arbiter.grant(key)                   // evict-then-grant, sequenced
                bridge.send(.engineGranted(key))
            }

        case .cancelEngine(let key):
            engineRuns[key]?.cancel()

        case .releaseEngine(let key):
            engineRuns[key] = nil
            Task { [arbiter] in await arbiter.release(key) }

        // UX routing
        case .openModelManager:
            modelManagerSignal += 1
        }
    }

    // MARK: - engine adapters (callbacks → token-carrying events)

    private func startShapeEngine(project: Project.ID, token: UInt64) {
        let key = JobKey(kind: .shape, project: project, token: token)
        guard let (stagedToken, staged) = stagedShapes[project], stagedToken == token else {
            dispatch(.shapeEngineFinished(project: project, token: token,
                                          result: .failure("The run's staged files were lost.")))
            return
        }
        guard let weights = ModelStore.shapeWeightsFile(for: staged.settings.model) else {
            dispatch(.shapeEngineFinished(project: project, token: token,
                                          result: .failure("\(staged.settings.model.label) weights are no longer installed.")))
            return
        }
        let bridge = bridge
        var run: ShapeEngine.Run!
        let request = ShapeEngine.Request(
            imageURL: staged.input,
            views: staged.views,
            output: staged.mesh,
            weightsURL: weights,
            quantize: staged.settings.quant.flag,
            steps: staged.settings.steps,
            guidance: Float(staged.settings.guidance),
            resolution: staged.settings.octree,
            seed: staged.seed,
            lowMemory: staged.settings.lowMemory)
        run = shapeEngine.generate(
            request,
            onProgress: { stage, _, fraction in
                if let mapped = Self.mapShapeStage(stage) {
                    bridge.send(.shapeEngineStage(project: project, token: token,
                                                  stage: mapped, fraction: fraction))
                }
            },
            onPreview: { url in
                Task { @MainActor in
                    guard let self = bridge.runtime, self.store.project(project) != nil,
                          self.state.shape[project]?.token == token else { return }
                    self.shapePreviews[project] = url
                }
            },
            onReport: { report in
                Task { @MainActor in
                    guard let self = bridge.runtime, self.store.project(project) != nil,
                          self.state.shape[project]?.token == token else { return }
                    self.lastShapeReport[project] = report
                }
            },
            onFinish: { outcome in
                let result: EngineResult
                switch outcome {
                case .success: result = .success
                case .failure(let message):
                    result = run.cancelled && !run.stoppedForMemory ? .cancelled : .failure(message)
                }
                bridge.send(.shapeEngineFinished(project: project, token: token, result: result))
            })
        engineRuns[key] = run
    }

    private func startPaintEngine(project: Project.ID, token: UInt64) {
        let key = JobKey(kind: .paint, project: project, token: token)
        guard let (stagedToken, staged) = stagedPaints[project], stagedToken == token else {
            dispatch(.paintEngineFinished(project: project, token: token,
                                          result: .failure("The run's staged files were lost.")))
            return
        }
        guard let weightsRoot = ModelStore.paintWeightsRoot(for: staged.settings.model) else {
            dispatch(.paintEngineFinished(project: project, token: token,
                                          result: .failure("Paint weights are no longer installed.")))
            return
        }
        let bridge = bridge
        let viewsDir = staged.outMesh.deletingLastPathComponent()
        let onProgress: (String, Double?) -> Void = { stage, fraction in
            if let mapped = Self.mapPaintStage(stage) {
                bridge.send(.paintEngineStage(project: project, token: token,
                                              stage: mapped, fraction: fraction))
            }
        }
        let onViews: (URL) -> Void = { url in
            Task { @MainActor in
                guard let self = bridge.runtime, self.store.project(project) != nil,
                      self.state.paint[project]?.token == token else { return }
                self.paintViewPreviews[project] = url
            }
        }
        var run: PaintEngine.Run!
        let onFinish: (GenerationOutcome) -> Void = { outcome in
            let result: EngineResult
            switch outcome {
            case .success: result = .success
            case .failure(let message):
                result = run.cancelled ? .cancelled : .failure(message)
            }
            bridge.send(.paintEngineFinished(project: project, token: token, result: result))
        }
        // Large → 2.1 PBR (albedo + metallic-roughness); Small → 2.0 Color (RGB).
        if staged.settings.model == .large {
            run = paintEngine.paintPBR(
                meshURL: staged.engineMesh, imageURL: staged.image,
                output: staged.outMesh, texture: staged.outTexture, mrTexture: staged.outMR,
                weightsRoot: weightsRoot,
                res: staged.settings.res, steps: staged.settings.steps, tex: staged.settings.tex,
                superres: staged.settings.superres, seed: staged.seed, viewsDir: viewsDir,
                onProgress: onProgress, onViews: onViews, onFinish: onFinish)
        } else {
            run = paintEngine.paint(
                meshURL: staged.engineMesh,      // decimated prep mesh when present (§4.5)
                imageURL: staged.image,
                output: staged.outMesh, texture: staged.outTexture,
                weightsRoot: weightsRoot,
                res: staged.settings.res, steps: staged.settings.steps, tex: staged.settings.tex,
                superres: staged.settings.superres, seed: staged.seed, viewsDir: viewsDir,
                onProgress: onProgress, onViews: onViews, onFinish: onFinish)
        }
        engineRuns[key] = run
    }

    // MARK: - engine progress → §4.4/§4.5 stages

    /// Hy3DMLX emits: "Conditioning image", "Denoising (k/N)", "Decoding shape",
    /// "Building mesh", "Done" (+ "Loading model…" on cache miss).
    static func mapShapeStage(_ stage: String) -> ShapeStage? {
        if stage.hasPrefix("Conditioning") { return .conditioning }   // "Conditioning image" / "Conditioning N views"
        if stage.hasPrefix("Denoising") {
            let (step, total) = parseProgress(stage)
            return .denoising(step: step, total: total)
        }
        if stage.hasPrefix("Decoding") { return .decoding }
        if stage.hasPrefix("Building mesh") { return .meshing }
        return nil                              // Loading model… / Done
    }

    /// HunyuanPaintMLX emits: "Loading paint model", "Unwrapping UVs", "Rendering
    /// control maps", "Painting (k/N)", "Decoding views", "Super-resolving",
    /// "Baking texture", "Done". "Unwrapping UVs" arrives with weights already
    /// resident, so it marks the Rendering stage boundary (§4.5 LoadingModel →
    /// Rendering: weights resident); inpainting has no separate engine signal and
    /// is passed through on completion.
    static func mapPaintStage(_ stage: String) -> PaintStage? {
        if stage.hasPrefix("Unwrapping") || stage.hasPrefix("Rendering") { return .rendering }
        if stage.hasPrefix("Painting") {
            let (step, total) = parseProgress(stage)
            return .denoising(step: step, total: total)
        }
        if stage.hasPrefix("Decoding") { return .decoding }
        if stage.hasPrefix("Super-resolving") { return .upscaling }
        if stage.hasPrefix("Baking") { return .baking }
        return nil                              // Loading paint model / Done
    }

    /// Extract "(k/N)" from an engine stage string; (0, 0) when absent.
    private static func parseProgress(_ stage: String) -> (Int, Int) {
        guard let open = stage.firstIndex(of: "("), let close = stage.firstIndex(of: ")"),
              open < close else { return (0, 0) }
        let parts = stage[stage.index(after: open)..<close].split(separator: "/")
        guard parts.count == 2, let k = Int(parts[0]), let n = Int(parts[1]) else { return (0, 0) }
        return (k, n)
    }
}
