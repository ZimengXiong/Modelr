import Foundation
import CoreGraphics
import ImageIO
import Compression

/// 3MF export for 3D printing. With a painted texture, every triangle gets one of a few
/// colors (the texture sampled per face, then reduced to `colorCount` colors with k-means) as
/// 3MF core `<basematerials>`, so slicers can map each color to a filament. Without a texture it
/// is plain geometry.
///
/// Vertices are welded by position: the painted mesh splits vertices along UV seams, which a
/// slicer would otherwise report as open edges.
enum ThreeMFExporter {
    static let defaultColorCount = 8
    /// Height the model is scaled to, in millimeters (the mesh itself spans about ±1 unit).
    static let printHeightMM: Float = 100

    static func encode(_ mesh: MeshExporter.MeshData, colorCount: Int = defaultColorCount) -> Data {
        let (welded, indices) = weld(mesh)
        let positions = toPrintSpace(welded)
        var palette: [SIMD3<Float>] = []
        var faceColor: [Int] = []
        if let uvs = mesh.uvs, let png = mesh.texturePNG, let texture = Texture(png: png) {
            let colors = faceColors(mesh, uvs: uvs, texture: texture)
            (palette, faceColor) = quantize(colors, k: max(1, min(colorCount, 32)))
        }
        let model = modelXML(positions: positions, indices: indices, palette: palette, faceColor: faceColor)
        return ZipWriter.archive([
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rels.utf8)),
            ("3D/3dmodel.model", model),
        ])
    }

    // MARK: - Geometry

    /// Merge vertices that share an exact position; drop triangles that collapse.
    static func weld(_ mesh: MeshExporter.MeshData) -> (positions: [Float], indices: [UInt32]) {
        var map: [SIMD3<UInt32>: UInt32] = [:]
        map.reserveCapacity(mesh.vertCount)
        var remap = [UInt32](repeating: 0, count: mesh.vertCount)
        var positions: [Float] = []
        positions.reserveCapacity(mesh.vertCount * 3)
        for i in 0..<mesh.vertCount {
            let x = mesh.verts[i * 3], y = mesh.verts[i * 3 + 1], z = mesh.verts[i * 3 + 2]
            // `+ 0` folds −0 into +0 so both weld together.
            let key = SIMD3((x + 0).bitPattern, (y + 0).bitPattern, (z + 0).bitPattern)
            if let existing = map[key] {
                remap[i] = existing
            } else {
                let id = UInt32(positions.count / 3)
                map[key] = id
                remap[i] = id
                positions += [x, y, z]
            }
        }
        var indices = [UInt32](repeating: 0, count: mesh.indices.count)
        for i in 0..<mesh.indices.count { indices[i] = remap[Int(mesh.indices[i])] }
        return (positions, indices)
    }

    /// Y-up model space → Z-up print space (slicers' convention: front faces −Y), scaled so the
    /// model stands `printHeightMM` tall with its base on the bed (z = 0), centered in x/y.
    static func toPrintSpace(_ p: [Float]) -> [Float] {
        guard !p.isEmpty else { return p }
        var out = [Float](repeating: 0, count: p.count)
        var lo = SIMD3<Float>(repeating: .infinity), hi = SIMD3<Float>(repeating: -.infinity)
        for i in Swift.stride(from: 0, to: p.count, by: 3) {
            let q = SIMD3(p[i], -p[i + 2], p[i + 1])
            out[i] = q.x; out[i + 1] = q.y; out[i + 2] = q.z
            lo = pointwiseMin(lo, q); hi = pointwiseMax(hi, q)
        }
        let height = hi.z - lo.z
        let scale = height > 0 ? printHeightMM / height : 1
        let center = SIMD3((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, lo.z)
        for i in Swift.stride(from: 0, to: out.count, by: 3) {
            out[i] = (out[i] - center.x) * scale
            out[i + 1] = (out[i + 1] - center.y) * scale
            out[i + 2] = (out[i + 2] - center.z) * scale
        }
        return out
    }

    // MARK: - Color

    /// RGBA8 pixels of the texture, top-left origin (the glTF UV convention the GLB path uses).
    struct Texture {
        let width: Int, height: Int
        let pixels: [UInt8]

        init?(png: Data) {
            guard let src = CGImageSourceCreateWithData(png as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            let w = image.width, h = image.height
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            let ok = buf.withUnsafeMutableBytes { raw -> Bool in
                guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h,
                                          bitsPerComponent: 8, bytesPerRow: w * 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                else { return false }
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else { return nil }
            width = w; height = h
            pixels = buf
        }

        func sample(u: Float, v: Float) -> SIMD3<Float> {
            let x = min(max(Int(u * Float(width)), 0), width - 1)
            let y = min(max(Int(v * Float(height)), 0), height - 1)
            let o = (y * width + x) * 4
            return SIMD3(Float(pixels[o]), Float(pixels[o + 1]), Float(pixels[o + 2])) / 255
        }
    }

    /// One color per triangle: the mean of the texture at its centroid and its three corners
    /// pulled slightly inward (corners alone can land on a neighbouring chart).
    static func faceColors(_ mesh: MeshExporter.MeshData, uvs: [Float], texture: Texture) -> [SIMD3<Float>] {
        var out = [SIMD3<Float>](repeating: .zero, count: mesh.faceCount)
        for f in 0..<mesh.faceCount {
            let a = Int(mesh.indices[f * 3]), b = Int(mesh.indices[f * 3 + 1]), c = Int(mesh.indices[f * 3 + 2])
            let ua = SIMD2(uvs[a * 2], uvs[a * 2 + 1])
            let ub = SIMD2(uvs[b * 2], uvs[b * 2 + 1])
            let uc = SIMD2(uvs[c * 2], uvs[c * 2 + 1])
            let center = (ua + ub + uc) / 3
            var sum = texture.sample(u: center.x, v: center.y)
            for corner in [ua, ub, uc] {
                let p = center + (corner - center) * 0.6
                sum += texture.sample(u: p.x, v: p.y)
            }
            out[f] = sum / 4
        }
        return out
    }

    /// k-means (k-means++ seeding, deterministic) on face colors. Returns the palette and each
    /// face's palette index. Fits on a sample for speed, then assigns every face.
    static func quantize(_ colors: [SIMD3<Float>], k: Int) -> (palette: [SIMD3<Float>], assignment: [Int]) {
        guard !colors.isEmpty else { return ([], []) }
        let stride = max(1, colors.count / 60_000)
        let sample = Swift.stride(from: 0, to: colors.count, by: stride).map { colors[$0] }
        var rng = SplitMix64(seed: 0x3D3F)

        func dist(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float { let d = a - b; return (d * d).sum() }
        func nearest(_ c: SIMD3<Float>, _ centers: [SIMD3<Float>]) -> (Int, Float) {
            var best = 0, bestD = Float.infinity
            for (i, m) in centers.enumerated() { let d = dist(c, m); if d < bestD { bestD = d; best = i } }
            return (best, bestD)
        }

        var centers = [sample[Int(rng.next() % UInt64(sample.count))]]
        var d2 = sample.map { dist($0, centers[0]) }
        while centers.count < min(k, sample.count) {
            let total = d2.reduce(0, +)
            guard total > 0 else { break }                       // fewer distinct colors than k
            var r = Float(Double(rng.next() % 1_000_000) / 1_000_000) * total
            var pick = sample.count - 1
            for (i, w) in d2.enumerated() { r -= w; if r <= 0 { pick = i; break } }
            centers.append(sample[pick])
            for i in sample.indices { d2[i] = min(d2[i], dist(sample[i], centers.last!)) }
        }

        for _ in 0..<12 {
            var sums = [SIMD3<Float>](repeating: .zero, count: centers.count)
            var counts = [Int](repeating: 0, count: centers.count)
            for c in sample { let (i, _) = nearest(c, centers); sums[i] += c; counts[i] += 1 }
            var moved: Float = 0
            for i in centers.indices where counts[i] > 0 {
                let m = sums[i] / Float(counts[i])
                moved = max(moved, dist(m, centers[i]))
                centers[i] = m
            }
            if moved < 1e-6 { break }
        }

        var assignment = colors.map { nearest($0, centers).0 }
        // Drop unused colors so every palette entry is a filament the model actually needs.
        let used = Set(assignment).sorted()
        if used.count < centers.count {
            var newIndex = [Int](repeating: 0, count: centers.count)
            for (n, old) in used.enumerated() { newIndex[old] = n }
            assignment = assignment.map { newIndex[$0] }
            centers = used.map { centers[$0] }
        }
        return (centers, assignment)
    }

    static func hex(_ c: SIMD3<Float>) -> String {
        func byte(_ x: Float) -> Int { Int(min(max((x * 255).rounded(), 0), 255)) }
        return String(format: "#%02X%02X%02XFF", byte(c.x), byte(c.y), byte(c.z))
    }

    // MARK: - XML

    static func modelXML(positions: [Float], indices: [UInt32], palette: [SIMD3<Float>], faceColor: [Int]) -> Data {
        var s = """
        <?xml version="1.0" encoding="UTF-8"?>
        <model unit="millimeter" xml:lang="en-US" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02">
         <metadata name="Application">Modelr</metadata>
         <resources>

        """
        let colored = !palette.isEmpty
        if colored {
            s += "  <basematerials id=\"1\">\n"
            for (i, c) in palette.enumerated() {
                s += "   <base name=\"Color \(i + 1)\" displaycolor=\"\(hex(c))\"/>\n"
            }
            s += "  </basematerials>\n"
        }
        s += colored ? "  <object id=\"2\" type=\"model\" pid=\"1\" pindex=\"0\">\n" : "  <object id=\"2\" type=\"model\">\n"
        s += "   <mesh>\n    <vertices>\n"
        var out = Data(s.utf8)
        out.reserveCapacity(positions.count * 20 + indices.count * 16)
        for i in Swift.stride(from: 0, to: positions.count, by: 3) {
            out.append(contentsOf: "     <vertex x=\"\(fmt(positions[i]))\" y=\"\(fmt(positions[i + 1]))\" z=\"\(fmt(positions[i + 2]))\"/>\n".utf8)
        }
        out.append(contentsOf: "    </vertices>\n    <triangles>\n".utf8)
        for f in 0..<(indices.count / 3) {
            let a = indices[f * 3], b = indices[f * 3 + 1], c = indices[f * 3 + 2]
            if a == b || b == c || a == c { continue }                 // collapsed by welding
            if colored {
                out.append(contentsOf: "     <triangle v1=\"\(a)\" v2=\"\(b)\" v3=\"\(c)\" pid=\"1\" p1=\"\(faceColor[f])\"/>\n".utf8)
            } else {
                out.append(contentsOf: "     <triangle v1=\"\(a)\" v2=\"\(b)\" v3=\"\(c)\"/>\n".utf8)
            }
        }
        out.append(contentsOf: """
            </triangles>
           </mesh>
          </object>
         </resources>
         <build>
          <item objectid="2"/>
         </build>
        </model>

        """.utf8)
        return out
    }

    private static func fmt(_ x: Float) -> String { String(format: "%.6g", x) }

    private static let contentTypes = """
    <?xml version="1.0" encoding="UTF-8"?>
    <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
     <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
     <Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/>
    </Types>
    """

    private static let rels = """
    <?xml version="1.0" encoding="UTF-8"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
     <Relationship Target="/3D/3dmodel.model" Id="rel0" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/>
    </Relationships>
    """
}

/// Deterministic PRNG so the same mesh always gets the same palette.
struct SplitMix64 {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Minimal ZIP writer (DEFLATE via Apple's Compression; no ZIP64, so each entry < 4 GB).
enum ZipWriter {
    static func archive(_ entries: [(name: String, data: Data)]) -> Data {
        var out = Data()
        var central = Data()
        for (name, data) in entries {
            let crc = CRC32.checksum(data)
            let deflated = deflate(data)
            let useDeflate = deflated != nil && deflated!.count < data.count
            let payload = useDeflate ? deflated! : data
            let method: UInt16 = useDeflate ? 8 : 0
            let nameBytes = Data(name.utf8)
            let offset = UInt32(out.count)

            out.le(UInt32(0x0403_4B50)); out.le(UInt16(20)); out.le(UInt16(0)); out.le(method)
            out.le(UInt16(0)); out.le(UInt16(0x21))                 // time, date (1980-01-01)
            out.le(crc); out.le(UInt32(payload.count)); out.le(UInt32(data.count))
            out.le(UInt16(nameBytes.count)); out.le(UInt16(0))
            out.append(nameBytes); out.append(payload)

            central.le(UInt32(0x0201_4B50)); central.le(UInt16(20)); central.le(UInt16(20))
            central.le(UInt16(0)); central.le(method); central.le(UInt16(0)); central.le(UInt16(0x21))
            central.le(crc); central.le(UInt32(payload.count)); central.le(UInt32(data.count))
            central.le(UInt16(nameBytes.count)); central.le(UInt16(0)); central.le(UInt16(0))
            central.le(UInt16(0)); central.le(UInt16(0)); central.le(UInt32(0)); central.le(offset)
            central.append(nameBytes)
        }
        let centralOffset = UInt32(out.count)
        out.append(central)
        out.le(UInt32(0x0605_4B50)); out.le(UInt16(0)); out.le(UInt16(0))
        out.le(UInt16(entries.count)); out.le(UInt16(entries.count))
        out.le(UInt32(central.count)); out.le(centralOffset); out.le(UInt16(0))
        return out
    }

    /// Raw DEFLATE (what ZIP method 8 stores); `COMPRESSION_ZLIB` emits it without a header.
    static func deflate(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let capacity = data.count + data.count / 10 + 1024
        var dst = Data(count: capacity)
        let written = dst.withUnsafeMutableBytes { d in
            data.withUnsafeBytes { s in
                compression_encode_buffer(d.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                          s.bindMemory(to: UInt8.self).baseAddress!, data.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        return dst.prefix(written)
    }
}

enum CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { raw in
            for b in raw.bindMemory(to: UInt8.self) { c = table[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return c ^ 0xFFFF_FFFF
    }
}

private extension Data {
    mutating func le(_ v: UInt32) { var x = v.littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
    mutating func le(_ v: UInt16) { var x = v.littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
}
