import XCTest
import AppKit
import CryptoKit

/// Multi-view input modes: model auto-selection, per-view storage + reordering, staging that
/// snapshots every view in model order, version bookkeeping, the multi-view catalog entry, and
/// download reuse of an existing local copy (no network).
@MainActor
final class MultiViewTests: XCTestCase {
    private var root: URL!
    private var store: ProjectStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("mv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store = ProjectStore(rootDir: root)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// 8×8 RGBA image with a transparent border (so no Vision cutout is attempted).
    private func viewImage(_ shade: UInt8) -> CGImage {
        let w = 8, h = 8
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for y in 2..<6 { for x in 2..<6 { let i = (y * w + x) * 4; px[i] = shade; px[i + 1] = shade; px[i + 2] = shade; px[i + 3] = 255 } }
        let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        return ctx.makeImage()!
    }

    func testInputModeSelectsMultiviewModelAndRestoresSingleChoice() {
        let p = store.newProject()
        store.setShapeModel(.large, for: p.id)
        store.setInputMode(.multiView, for: p.id)
        XCTAssertEqual(store.project(p.id)!.shapeModel, .multiview)
        XCTAssertEqual(store.project(p.id)!.resolvedSettings.model, .multiview)
        store.setShapeModel(.small, for: p.id)                         // incompatible: ignored
        XCTAssertEqual(store.project(p.id)!.shapeModel, .multiview)
        store.setInputMode(.sheet, for: p.id)
        XCTAssertEqual(store.project(p.id)!.shapeModel, .multiview)
        store.setInputMode(.single, for: p.id)
        XCTAssertEqual(store.project(p.id)!.shapeModel, .large, "returns to the single-view model")
        store.setShapeModel(.multiview, for: p.id)                     // allowed for one image
        XCTAssertEqual(store.project(p.id)!.resolvedSettings.model, .multiview)
    }

    func testEachModeRemembersItsOwnModel() {
        let p = store.newProject()
        store.setShapeModel(.large, for: p.id)
        store.setInputMode(.multiView, for: p.id)
        XCTAssertEqual(store.project(p.id)!.shapeModel, .multiview, "first entry defaults to MV Turbo")
        store.setShapeModel(.multiviewStandard, for: p.id)
        store.setInputMode(.sheet, for: p.id)                          // multi → multi keeps the choice
        XCTAssertEqual(store.project(p.id)!.effectiveShapeModel, .multiviewStandard)
        store.setInputMode(.single, for: p.id)
        XCTAssertEqual(store.project(p.id)!.shapeModel, .large)
        store.setInputMode(.multiView, for: p.id)
        XCTAssertEqual(store.project(p.id)!.shapeModel, .multiviewStandard, "multi-view choice restored")
        store.setShapeModel(.small, for: p.id)                         // single-view model refused here
        XCTAssertEqual(store.project(p.id)!.shapeModel, .multiviewStandard)
    }

    func testAutoPaintFlagPersists() {
        let p = store.newProject()
        XCTAssertFalse(store.project(p.id)!.autoPaint)
        store.setAutoPaint(true, for: p.id)
        XCTAssertTrue(ProjectStore(rootDir: root).project(p.id)!.autoPaint)
    }

    func testMultiviewCatalogVariants() {
        for (id, sub) in [(ModelID.shapeMultiviewFast, "hunyuan3d-dit-v2-mv-fast"), (.shapeMultiviewStandard, "hunyuan3d-dit-v2-mv")] {
            let m = ModelCatalog.model(id)
            XCTAssertEqual(m.repo, "tencent/Hunyuan3D-2mv")
            XCTAssertEqual(m.remoteURL(for: m.files[1]).path, "/tencent/Hunyuan3D-2mv/resolve/\(m.revision!)/\(sub)/model.fp16.safetensors")
            XCTAssertEqual(id.kind, .shape)
        }
        XCTAssertEqual(Set(ModelCatalog.all.map(\.id)), Set(ModelID.allCases))
    }

    func testMultiviewPresetStepsAndDefaults() {
        XCTAssertEqual(ShapeModel.multiview.defaultSteps, 5)
        XCTAssertEqual(QualityPreset.fast.steps(for: .multiview), 5)
        XCTAssertEqual(ShapeModel.multiview.modelID, .shapeMultiview)
        XCTAssertEqual(ShapeModel(legacyRaw: "multiview"), .multiview)
        XCTAssertEqual(ShapeModel.compatible(with: .multiView), [.multiview, .multiviewFast, .multiviewStandard])
        XCTAssertEqual(ShapeModel.compatible(with: .single), [.small, .large, .multiview])
        XCTAssertEqual(ShapeModel.multiviewFast.defaultSteps, 30)
        XCTAssertEqual(ShapeModel.multiviewStandard.modelID, .shapeMultiviewStandard)
        XCTAssertEqual(ShapeModel(legacyRaw: "multiviewStandard"), .multiviewStandard)
    }

    func testViewsReplaceRemoveAndSwap() async {
        let p = store.newProject()
        store.setInputMode(.multiView, for: p.id)
        await store.setViewImage(viewImage(10), side: .front, for: p.id)
        await store.setViewImage(viewImage(20), side: .back, for: p.id)
        var proj = store.project(p.id)!
        XCTAssertTrue(store.hasShapeInput(proj))
        let frontFile = proj.viewImages[.front]!
        store.moveViewImage(.front, to: .back, for: p.id)              // swap
        proj = store.project(p.id)!
        XCTAssertEqual(proj.viewImages[.back], frontFile)
        store.moveViewImage(.back, to: .left, for: p.id)               // move into an empty slot
        proj = store.project(p.id)!
        XCTAssertEqual(proj.viewImages[.left], frontFile)
        XCTAssertNil(proj.viewImages[.back])
        await store.setViewImage(viewImage(30), side: .left, for: p.id)      // replace deletes the old file
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("projects/\(p.id.uuidString)/\(frontFile)").path))
        store.removeViewImage(.front, for: p.id)
        store.removeViewImage(.left, for: p.id)
        XCTAssertFalse(store.hasShapeInput(store.project(p.id)!))
    }

    func testStageCommitAndDeleteMultiviewRun() async throws {
        let p = store.newProject()
        store.setInputMode(.multiView, for: p.id)
        for (side, shade) in [(ViewSide.right, UInt8(40)), (.front, 10), (.back, 30)] {
            await store.setViewImage(viewImage(shade), side: side, for: p.id)
        }
        let staged = try store.stageShapeRun(for: p.id)
        XCTAssertEqual(staged.views.map(\.side), [.front, .back, .right], "model order: front, left, back, right")
        XCTAssertEqual(staged.settings.model, .multiview)
        XCTAssertEqual(staged.inputMode, .multiView)
        for v in staged.views { XCTAssertTrue(FileManager.default.fileExists(atPath: v.url.path)) }

        try Data(repeating: 7, count: 64).write(to: staged.mesh)
        XCTAssertNil(store.commitShapeRun(staged, peakMemoryBytes: 123))
        let gen = store.project(p.id)!.generations.last!
        XCTAssertEqual(gen.viewFilesRaw?.count, 3)
        XCTAssertEqual(gen.peakMemoryBytes, 123)
        XCTAssertEqual(gen.shapeModel, .multiview)

        // Restoring a multi-view version brings its views back into Multi View.
        store.setInputMode(.single, for: p.id)
        store.restoreGeneration(gen.id, for: p.id)
        XCTAssertEqual(store.project(p.id)!.inputMode, .multiView)
        XCTAssertEqual(Set(store.project(p.id)!.viewImages.keys), [.front, .back, .right])

        store.deleteGeneration(gen.id, for: p.id)
        for v in staged.views { XCTAssertFalse(FileManager.default.fileExists(atPath: v.url.path)) }
    }

    func testStagingWithoutViewsFails() {
        let p = store.newProject()
        store.setInputMode(.sheet, for: p.id)
        XCTAssertThrowsError(try store.stageShapeRun(for: p.id))
    }

    func testSheetSplitStoredSeparatelyFromMultiView() {
        let p = store.newProject()
        store.setInputMode(.sheet, for: p.id)
        let png = BackgroundRemover.pngData(viewImage(50))!
        let regions = [SheetRegion(id: 0, x: 0, y: 0, width: 4, height: 4, sideRaw: "back", detectedText: "BACK")]
        store.applySheetSplit(grid: .grid2x2, regions: regions, views: [.back: png], for: p.id)
        let proj = store.project(p.id)!
        XCTAssertEqual(proj.sheetRegions, regions)
        XCTAssertEqual(store.shapeViewURLs(for: proj).map(\.side), [.back])
        XCTAssertTrue(proj.viewImages.isEmpty, "Multi View uploads are untouched")
    }

    func testStaleViewImportIsDroppedAfterRemove() async {
        let p = store.newProject()
        store.setInputMode(.multiView, for: p.id)
        await store.setViewImage(viewImage(10), side: .front, for: p.id)
        let gen = store.inputGeneration(p.id)                      // an import "starts" here
        store.removeViewImage(.front, for: p.id)                   // user removes before it lands
        let png = BackgroundRemover.pngData(viewImage(20))!
        store.writeViewImage(.success(png), side: .front, for: p.id, generation: gen)
        XCTAssertNil(store.project(p.id)!.viewImages[.front], "stale import must not resurrect the view")
        XCTAssertNil(store.importErrors[p.id])
        // A fresh generation applies normally.
        store.writeViewImage(.success(png), side: .front, for: p.id, generation: store.inputGeneration(p.id))
        XCTAssertNotNil(store.project(p.id)!.viewImages[.front])
    }

    func testStaleViewImportErrorDoesNotReinsertDeletedProject() {
        let p = store.newProject()
        let gen = store.inputGeneration(p.id)
        store.delete(p.id)
        store.writeViewImage(.processFailed, side: .front, for: p.id, generation: gen)
        XCTAssertNil(store.importErrors[p.id])
    }

    func testSingleRestoreWithMissingSnapshotKeepsCurrentFiles() throws {
        let p = store.newProject()
        let tiny = Data(base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!
        let img = root.appendingPathComponent("in.png")
        try tiny.write(to: img)
        store.setImage(fromURL: img, for: p.id)
        let staged = try store.stageShapeRun(for: p.id)
        try Data(repeating: 7, count: 64).write(to: staged.mesh)
        XCTAssertNil(store.commitShapeRun(staged))
        let gen = store.project(p.id)!.generations.last!
        let dir = projectDir(p.id)
        // Lose the version's input snapshot, then mark the working files so we can tell them apart.
        try FileManager.default.removeItem(at: dir.appendingPathComponent(gen.inputFileName))
        try Data([1, 2, 3]).write(to: dir.appendingPathComponent("input.png"))
        let before = store.project(p.id)!
        store.restoreGeneration(gen.id, for: p.id)
        XCTAssertNotNil(store.importErrors[p.id])
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("input.png")), Data([1, 2, 3]))
        XCTAssertEqual(store.project(p.id)!.inputImageName, before.inputImageName)
        XCTAssertEqual(store.project(p.id)!.sourceImageName, before.sourceImageName)
        if let src = before.sourceImageName {
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(src).path))
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("restore_") }
        XCTAssertTrue(leftovers.isEmpty, "temp copies are cleaned up")
    }

    func testSheetSplitKeepsUnchangedSideFiles() {
        let p = store.newProject()
        store.setInputMode(.sheet, for: p.id)
        let png = BackgroundRemover.pngData(viewImage(50))!
        let png2 = BackgroundRemover.pngData(viewImage(80))!
        store.applySheetSplit(grid: .grid2x2, regions: [], views: [.back: png, .front: png], for: p.id)
        let before = store.project(p.id)!.sheetViewImages
        store.applySheetSplit(grid: .grid2x2, regions: [], views: [.back: png, .front: png2],
                              unchangedSides: [.back], for: p.id)
        let after = store.project(p.id)!.sheetViewImages
        XCTAssertEqual(after[.back], before[.back])
        XCTAssertNotEqual(after[.front], before[.front])
        let dir = projectDir(p.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(after[.back]!).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(before[.front]!).path))
    }

    // MARK: runtime/storage fixes

    private func projectDir(_ id: Project.ID) -> URL {
        root.appendingPathComponent("projects/\(id.uuidString)", isDirectory: true)
    }

    func testRestoreWithMissingViewSnapshotKeepsOldViewsAndSetsError() async throws {
        let p = store.newProject()
        store.setInputMode(.multiView, for: p.id)
        await store.setViewImage(viewImage(10), side: .front, for: p.id)
        await store.setViewImage(viewImage(20), side: .back, for: p.id)
        let staged = try store.stageShapeRun(for: p.id)
        try Data(repeating: 7, count: 64).write(to: staged.mesh)
        XCTAssertNil(store.commitShapeRun(staged))
        let gen = store.project(p.id)!.generations.last!
        let missing = projectDir(p.id).appendingPathComponent(gen.viewFilesRaw!["front"]!)
        try FileManager.default.removeItem(at: missing)

        await store.setViewImage(viewImage(50), side: .front, for: p.id)
        await store.setViewImage(viewImage(60), side: .left, for: p.id)
        let old = store.project(p.id)!.viewImages
        store.clearImportError(p.id)

        store.restoreGeneration(gen.id, for: p.id)
        XCTAssertEqual(store.project(p.id)!.viewImages, old, "a failed restore must keep the old views")
        XCTAssertNotNil(store.importErrors[p.id])
        for name in old.values {
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: projectDir(p.id).appendingPathComponent(name).path))
        }
        XCTAssertEqual(store.project(p.id)!.inputMode, .multiView)
    }

    func testRestoringPaintVersionOfMultiviewKeepsSingleModeFiles() async throws {
        let p = store.newProject()
        store.setInputMode(.multiView, for: p.id)
        await store.setViewImage(viewImage(10), side: .front, for: p.id)
        await store.setViewImage(viewImage(20), side: .back, for: p.id)
        let stagedShape = try store.stageShapeRun(for: p.id)
        try Data(repeating: 7, count: 64).write(to: stagedShape.mesh)
        XCTAssertNil(store.commitShapeRun(stagedShape))
        let shapeGen = store.project(p.id)!.generations.last!

        store.setInputMode(.single, for: p.id)
        let singleSrc = root.appendingPathComponent("single.png")
        try BackgroundRemover.pngData(viewImage(90))!.write(to: singleSrc)
        store.setImage(fromURL: singleSrc, for: p.id)
        let singleSource = store.project(p.id)!.sourceImageName!
        let singleInput = store.project(p.id)!.inputImageName!
        let sourceURL = projectDir(p.id).appendingPathComponent(singleSource)
        let inputURL = projectDir(p.id).appendingPathComponent(singleInput)
        let sourceBytes = try Data(contentsOf: sourceURL)
        let inputBytes = try Data(contentsOf: inputURL)

        let paint = try store.stagePaintRun(for: p.id)
        try Data(repeating: 8, count: 64).write(to: paint.outMesh)
        try Data(repeating: 9, count: 64).write(to: paint.outTexture)
        XCTAssertNil(store.commitPaintRun(paint))
        let paintGen = store.project(p.id)!.generations.last!
        XCTAssertEqual(paintGen.viewFilesRaw, shapeGen.viewFilesRaw)
        XCTAssertEqual(paintGen.inputModeRaw, shapeGen.inputModeRaw)

        store.restoreGeneration(paintGen.id, for: p.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceURL.path), "source survives")
        XCTAssertEqual(try Data(contentsOf: sourceURL), sourceBytes, "single-mode source is untouched")
        XCTAssertEqual(try Data(contentsOf: inputURL), inputBytes, "single-mode input is untouched")
        XCTAssertEqual(store.project(p.id)!.sourceImageName, singleSource)
        XCTAssertEqual(store.project(p.id)!.inputImageName, singleInput)
    }

    func testStepsPreservedWhenEffectiveModelDoesNotChange() {
        let p = store.newProject()
        store.setAdvancedMode(true, for: p.id)
        store.setSteps(17, for: p.id)
        store.setInputMode(.multiView, for: p.id)          // small -> multiview: defaults reset
        XCTAssertEqual(store.project(p.id)!.steps, ShapeModel.multiview.defaultSteps)
        store.setSteps(17, for: p.id)
        store.setInputMode(.sheet, for: p.id)              // effective model stays multiview
        XCTAssertEqual(store.project(p.id)!.steps, 17)
        store.setInputMode(.single, for: p.id)             // multiview -> small: defaults reset
        XCTAssertEqual(store.project(p.id)!.steps, ShapeModel.small.defaultSteps)
    }

    func testPinnedHubCandidateIgnoresOtherRevisions() throws {
        let hub = root.appendingPathComponent("hub", isDirectory: true)
        let repo = "tencent/Hunyuan3D-2mv"
        let revision = "3a761b539b29fe4ff64714813aa9560fd66f5de0"
        let pinnedDir = hub.appendingPathComponent("models--tencent--Hunyuan3D-2mv/snapshots/\(revision)/hunyuan3d-dit-v2-mv-turbo")
        let otherDir = hub.appendingPathComponent("models--tencent--Hunyuan3D-2mv/snapshots/other-revision/hunyuan3d-dit-v2-mv-turbo")
        for dir in [pinnedDir, otherDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("config".utf8).write(to: dir.appendingPathComponent("config.yaml"))
        }
        let pinned = ModelCatalog.pinnedHubCandidate(
            repo: repo, revision: revision, subfolder: "hunyuan3d-dit-v2-mv-turbo",
            filePath: "config.yaml", hubRoot: hub)
        XCTAssertEqual(pinned?.resolvingSymlinksInPath().path,
                       pinnedDir.appendingPathComponent("config.yaml").resolvingSymlinksInPath().path)
        XCTAssertFalse(pinned!.path.contains("other-revision"))
        XCTAssertNil(ModelCatalog.pinnedHubCandidate(
            repo: repo, revision: nil, subfolder: "hunyuan3d-dit-v2-mv-turbo",
            filePath: "config.yaml", hubRoot: hub), "unpinned entries do not scan snapshots")
    }

    func testOrphanSweepCoversViewsAndSheetViews() async throws {
        let p = store.newProject()
        store.setInputMode(.multiView, for: p.id)
        await store.setViewImage(viewImage(10), side: .front, for: p.id)
        let dir = projectDir(p.id)
        let kept = store.project(p.id)!.viewImages[.front]!
        let orphanView = dir.appendingPathComponent("view_back_deadbeef.png")
        let orphanSheetView = dir.appendingPathComponent("sheetview_front_deadbeef.png")
        let orphanSheet = dir.appendingPathComponent("sheet_deadbeef.png")
        let orphanSource = dir.appendingPathComponent("source.jpg")
        for url in [orphanView, orphanSheetView, orphanSheet, orphanSource] {
            try Data(repeating: 3, count: 16).write(to: url)
        }
        _ = ProjectStore(rootDir: root)                    // load() runs the orphan sweep
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent(kept).path))
        for url in [orphanView, orphanSheetView, orphanSheet, orphanSource] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) survived")
        }
    }

    // MARK: catalog + downloads

    func testMultiviewCatalogPointsAtOfficialSubfolder() {
        let m = ModelCatalog.model(.shapeMultiview)
        XCTAssertEqual(m.repo, "tencent/Hunyuan3D-2mv")
        let url = m.remoteURL(for: m.files.first { $0.path == "model.fp16.safetensors" }!)
        XCTAssertTrue(url.absoluteString.contains("/resolve/\(m.revision!)/hunyuan3d-dit-v2-mv-turbo/model.fp16.safetensors"))
        XCTAssertFalse(ModelCatalog.everything.contains(.shapeMultiview), "onboarding bundles stay the four core models")
        XCTAssertEqual(ModelID.shapeMultiview.kind, .shape)
    }

    func testDownloadReusesLocalCopyWithoutNetwork() throws {
        let data = Data((0..<4096).map { UInt8($0 % 251) })
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let src = root.appendingPathComponent("cache/model.fp16.safetensors")
        try FileManager.default.createDirectory(at: src.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: src)
        let cat = CatalogModel(id: .shapeMultiview, displayName: "T", detail: "", repo: "x/y", revision: nil,
                               files: [CatalogFile(path: "model.fp16.safetensors", bytes: Int64(data.count), sha256: digest)])
        var config = DownloadManager.Configuration(rootDir: root.appendingPathComponent("models"))
        config.catalog = { _ in cat }
        config.remoteURL = { _, _ in URL(string: "http://127.0.0.1:9/unreachable")! }   // must not be used
        config.localSources = { _, _ in [src] }
        let sink = EventSink()
        let manager = DownloadManager(configuration: config) { sink.append($0) }
        manager.start(.shapeMultiview, attempt: 1)
        XCTAssertTrue(sink.wait { $0.contains(.downloadCompleted(.shapeMultiview, attempt: 1)) }, "\(sink.all)")
        manager.verify(.shapeMultiview, attempt: 1)
        XCTAssertTrue(sink.wait { $0.contains(.verifyFinished(.shapeMultiview, attempt: 1, error: nil)) }, "\(sink.all)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: src.path), "source is never moved")
    }
}
