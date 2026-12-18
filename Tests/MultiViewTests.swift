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

    func testViewsReplaceRemoveAndSwap() {
        let p = store.newProject()
        store.setInputMode(.multiView, for: p.id)
        store.setViewImage(viewImage(10), side: .front, for: p.id)
        store.setViewImage(viewImage(20), side: .back, for: p.id)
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
        store.setViewImage(viewImage(30), side: .left, for: p.id)      // replace deletes the old file
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("projects/\(p.id.uuidString)/\(frontFile)").path))
        store.removeViewImage(.front, for: p.id)
        store.removeViewImage(.left, for: p.id)
        XCTAssertFalse(store.hasShapeInput(store.project(p.id)!))
    }

    func testStageCommitAndDeleteMultiviewRun() throws {
        let p = store.newProject()
        store.setInputMode(.multiView, for: p.id)
        for (side, shade) in [(ViewSide.right, UInt8(40)), (.front, 10), (.back, 30)] {
            store.setViewImage(viewImage(shade), side: side, for: p.id)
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
