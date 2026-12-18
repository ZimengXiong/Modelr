import XCTest

/// 3MF export: a valid OPC zip, per-triangle colors from the texture, welded seams,
/// Z-up print space at a printable size.
final class ThreeMFExporterTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("3mf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    /// Tetrahedron in the app's .mesh/.tmesh layout.
    private func meshFile(uvs: Bool) throws -> URL {
        var d = Data()
        func i32(_ v: Int32) { var x = v.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func f32(_ v: Float) { var x = v.bitPattern.littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        i32(4); i32(4)
        MeshExporterTests.verts.forEach(f32)
        MeshExporterTests.normals.forEach(f32)
        if uvs { MeshExporterTests.uvs.forEach(f32) }
        MeshExporterTests.faces.forEach { i32(Int32($0)) }
        let url = dir.appendingPathComponent(uvs ? "m.tmesh" : "m.mesh")
        try d.write(to: url)
        return url
    }

    private func unzip(_ archive: URL, _ entry: String) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        p.arguments = ["-p", archive.path, entry]
        let pipe = Pipe()
        p.standardOutput = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, "unzip \(entry)")
        return String(decoding: data, as: UTF8.self)
    }

    func testPaintedMeshExportsColoredTrianglesInAValidPackage() throws {
        let tex = dir.appendingPathComponent("t.png")
        try MeshExporterTests.tinyPNG.write(to: tex)
        let dest = dir.appendingPathComponent("m.3mf")
        try MeshExporter.export(meshURL: try meshFile(uvs: true), texture: tex, format: .threeMF, to: dest)

        // unzip treats [] as a wildcard, hence the escapes.
        XCTAssertTrue(try unzip(dest, "\\[Content_Types\\].xml").contains("3dmanufacturing-3dmodel+xml"))
        XCTAssertTrue(try unzip(dest, "_rels/.rels").contains("/3D/3dmodel.model"))
        let model = try unzip(dest, "3D/3dmodel.model")
        XCTAssertTrue(model.contains("unit=\"millimeter\""))
        XCTAssertEqual(model.components(separatedBy: "<base ").count - 1, 1)    // a 1-pixel texture: one color
        XCTAssertEqual(model.components(separatedBy: "<vertex ").count - 1, 4)
        XCTAssertEqual(model.components(separatedBy: "pid=\"1\" p1=\"0\"").count - 1, 4)
    }

    func testShapeOnlyExportIsPlainGeometry() throws {
        let dest = dir.appendingPathComponent("s.3mf")
        try MeshExporter.export(meshURL: try meshFile(uvs: false), texture: nil, format: .threeMF, to: dest)
        let model = try unzip(dest, "3D/3dmodel.model")
        XCTAssertFalse(model.contains("basematerials"))
        XCTAssertEqual(model.components(separatedBy: "<triangle ").count - 1, 4)
    }

    func testPrintSpaceIsZUpOnTheBedAtPrintHeight() {
        // Y-up input 0…2 tall → Z-up, base at z = 0, top at the print height.
        let out = ThreeMFExporter.toPrintSpace([0, 0, 0,   0, 2, 0,   1, 0, 1])
        let zs = [out[2], out[5], out[8]]
        XCTAssertEqual(zs.min()!, 0, accuracy: 1e-4)
        XCTAssertEqual(zs.max()!, ThreeMFExporter.printHeightMM, accuracy: 1e-3)
        XCTAssertEqual(out[5], ThreeMFExporter.printHeightMM, accuracy: 1e-3)  // the tall vertex points up
    }

    func testWeldMergesSeamDuplicates() {
        // Two triangles sharing an edge, written with duplicated (seam) vertices.
        let v: [Float] = [0, 0, 0,  1, 0, 0,  0, 1, 0,   1, 0, 0,  0, 1, 0,  1, 1, 0]
        let mesh = MeshExporter.MeshData(
            vertCount: 6, faceCount: 2, verts: v, normals: [Float](repeating: 0, count: 18), uvs: nil,
            indices: [0, 1, 2, 3, 5, 4], rawVerts: Data(), rawNormals: Data(), rawUVs: nil,
            rawFaces: Data(), texturePNG: nil, metallicRoughnessPNG: nil)
        let (positions, indices) = ThreeMFExporter.weld(mesh)
        XCTAssertEqual(positions.count / 3, 4)
        XCTAssertEqual(indices, [0, 1, 2, 1, 3, 2])
    }

    func testQuantizeFindsTheDistinctColorsAndDropsUnusedOnes() {
        let red = SIMD3<Float>(1, 0, 0), blue = SIMD3<Float>(0, 0, 1)
        let colors = Array(repeating: red, count: 50) + Array(repeating: blue, count: 30)
        let (palette, assignment) = ThreeMFExporter.quantize(colors, k: 8)
        XCTAssertEqual(palette.count, 2)
        XCTAssertEqual(Set(assignment[0..<50]).count, 1)
        XCTAssertNotEqual(assignment[0], assignment[79])
    }
}
