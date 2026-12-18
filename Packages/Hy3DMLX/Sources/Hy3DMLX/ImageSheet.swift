import Foundation
import CoreGraphics
#if canImport(Vision)
import Vision
#endif

/// Splitting a single "reference sheet" image (four views of one object) into per-view
/// conditioning images for the multi-view pipeline. Host-side CoreGraphics + optional Vision
/// (OCR for view labels, foreground masks for non-uniform backgrounds) — no MLX here.
///
/// Pipeline per cell: grid cell (or a user-adjusted crop) → background estimate from the cell's
/// border ring → foreground mask (colour distance, or the source alpha when present) → OCR text
/// boxes and thin border artefacts removed → small specks dropped (connected components) →
/// interior holes filled → tight crop + margin, RGBA with the mask as alpha. Aspect ratio is never
/// changed; the model's preprocessor then recenters every view with the same 15% border.
public enum SheetLayout: String, CaseIterable, Sendable, Codable {
    /// 2 rows × 2 columns, reading order: top-left, top-right, bottom-left, bottom-right.
    case grid2x2 = "2x2"
    /// 1 row × 4 columns (horizontal strip), left to right.
    case row1x4 = "1x4"
    /// 4 rows × 1 column (vertical strip), top to bottom.
    case column4x1 = "4x1"

    public var rows: Int { self == .grid2x2 ? 2 : (self == .row1x4 ? 1 : 4) }
    public var cols: Int { self == .grid2x2 ? 2 : (self == .row1x4 ? 4 : 1) }

    /// Aspect-ratio guess: a strip is ≳2.5:1, otherwise a 2×2 grid.
    public static func guess(width: Int, height: Int) -> SheetLayout {
        let r = Double(width) / Double(max(height, 1))
        if r >= 2.5 { return .row1x4 }
        if r <= 0.4 { return .column4x1 }
        return .grid2x2
    }
}

/// One detected text label on the sheet (pixel rect, top-left origin).
public struct SheetLabel: Sendable {
    public let text: String
    public let rect: CGRect
    public let slot: ViewSlot?
}

/// One grid cell of a sheet: its crop rect (pixels, top-left origin) and the OCR-detected view.
public struct SheetCell: Sendable {
    public let index: Int
    public var rect: CGRect
    public var detectedSlot: ViewSlot?
    public var detectedText: String?
}

public struct SheetSplit {
    public let layout: SheetLayout
    public let cells: [SheetCell]
    public let labels: [SheetLabel]
    /// Extracted views in the order they were assigned (only non-empty, assigned cells).
    public let views: [ViewImage]
    public let warnings: [String]
}

public enum SheetError: Error, LocalizedError {
    case unreadable
    case orderNeeded(detected: String)
    case badOrder(String)
    case emptyCell(Int)

    public var errorDescription: String? {
        switch self {
        case .unreadable: return "Couldn't read the image sheet."
        case .orderNeeded(let d):
            return "Couldn't detect view labels for every cell (\(d)). Pass an explicit order, e.g. --order front,left,back,right (use - to skip a cell)."
        case .badOrder(let s): return "Invalid view order: \(s). Use four comma-separated values from front,left,back,right,-."
        case .emptyCell(let i): return "Cell \(i + 1) has no object after background removal."
        }
    }
}

public enum ImageSheet {
    // MARK: grid

    /// Evenly divided grid cells in reading order (pixel rects, top-left origin).
    public static func cells(for layout: SheetLayout, width: Int, height: Int) -> [CGRect] {
        let cw = Double(width) / Double(layout.cols), ch = Double(height) / Double(layout.rows)
        var out: [CGRect] = []
        for r in 0 ..< layout.rows {
            for c in 0 ..< layout.cols {
                out.append(CGRect(x: (Double(c) * cw).rounded(), y: (Double(r) * ch).rounded(),
                                  width: cw.rounded(.down), height: ch.rounded(.down)))
            }
        }
        return out
    }

    /// Parse a `front,left,back,right` order string; `-`/`skip` leaves a cell unused.
    public static func parseOrder(_ s: String, count: Int = 4) throws -> [ViewSlot?] {
        let parts = s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        guard parts.count == count else { throw SheetError.badOrder(s) }
        var out: [ViewSlot?] = []
        var seen = Set<ViewSlot>()
        for p in parts {
            if p == "-" || p == "skip" || p == "none" { out.append(nil); continue }
            guard let v = ViewSlot(name: p), seen.insert(v).inserted else { throw SheetError.badOrder(s) }
            out.append(v)
        }
        return out
    }

    // MARK: OCR

    /// Map label text to a view. Ambiguous text (two directions) maps to nil.
    public static func slot(forLabel text: String) -> ViewSlot? {
        let t = text.lowercased()
        let hits: [(ViewSlot, [String])] = [
            (.front, ["front"]), (.back, ["back", "rear"]),
            (.left, ["left"]), (.right, ["right"]),
        ]
        let found = hits.filter { _, keys in keys.contains { t.range(of: "\\b\($0)\\b", options: .regularExpression) != nil } }
        return found.count == 1 ? found[0].0 : nil
    }

    /// Recognize text on the sheet (Apple Vision). Empty when Vision is unavailable.
    public static func recognizeLabels(in image: CGImage) -> [SheetLabel] {
        #if canImport(Vision)
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([req])) != nil, let results = req.results else { return [] }
        let W = CGFloat(image.width), H = CGFloat(image.height)
        return results.compactMap { obs in
            guard let cand = obs.topCandidates(1).first else { return nil }
            let b = obs.boundingBox                                  // normalized, bottom-left origin
            let rect = CGRect(x: b.minX * W, y: (1 - b.maxY) * H, width: b.width * W, height: b.height * H)
            return SheetLabel(text: cand.string, rect: rect, slot: slot(forLabel: cand.string))
        }
        #else
        return []
        #endif
    }

    /// Grid cells + OCR assignment (each cell gets the unique view label whose box centre lies in it).
    public static func detect(image: CGImage, layout: SheetLayout, ocr: Bool = true) -> (cells: [SheetCell], labels: [SheetLabel]) {
        let rects = cells(for: layout, width: image.width, height: image.height)
        let labels = ocr ? recognizeLabels(in: image) : []
        var out = rects.enumerated().map { SheetCell(index: $0.offset, rect: $0.element) }
        for i in out.indices {
            let inCell = labels.filter { $0.slot != nil && out[i].rect.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }
            let slots = Set(inCell.compactMap(\.slot))
            if slots.count == 1 { out[i].detectedSlot = slots.first; out[i].detectedText = inCell.first?.text }
        }
        // A view detected in two cells is ambiguous → drop both.
        let counts = Dictionary(grouping: out.compactMap(\.detectedSlot), by: { $0 }).mapValues(\.count)
        for i in out.indices where (out[i].detectedSlot.map { counts[$0] ?? 0 } ?? 0) > 1 {
            out[i].detectedSlot = nil
        }
        return (out, labels)
    }

    // MARK: extraction

    /// Extract one view from `crop` (pixels, top-left origin): remove background, text and margins,
    /// return a tight RGBA image (alpha = object mask) with a small transparent margin, or nil if
    /// the crop holds no object.
    public static func extract(from image: CGImage, crop: CGRect, excluding textRects: [CGRect] = [],
                               useVisionFallback: Bool = true) -> CGImage? {
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let r = crop.integral.intersection(full)
        guard r.width >= 8, r.height >= 8, let cell = image.cropping(to: r) else { return nil }
        // Per-pixel work runs on a copy capped at 2048 px on the long side: a 100 MP sheet would
        // otherwise allocate ~400 MB of RGBA per cell.
        guard let analysis = downscaled(cell, maxSide: 2048), var px = RGBA8(analysis) else { return nil }
        let w = px.w, h = px.h
        let sx = CGFloat(w) / CGFloat(cell.width), sy = CGFloat(h) / CGFloat(cell.height)

        // 1) foreground mask
        var mask: [UInt8]
        if px.hasTransparency {
            mask = px.alphaMask(threshold: 128)
        } else {
            let (bg, uniform) = px.borderBackground()
            if uniform < 0.6, useVisionFallback, let vm = visionMask(analysis, w: w, h: h) {
                mask = vm
            } else {
                mask = px.colorKeyMask(bg: bg, threshold: 28)
            }
        }
        // 2) remove OCR text boxes (expanded) that fall inside this crop
        for t in textRects {
            let local = t.insetBy(dx: -t.width * 0.15 - 2, dy: -t.height * 0.25 - 2)
                .offsetBy(dx: -r.minX, dy: -r.minY)
            guard !local.isNull, local.width > 0, local.height > 0,
                  local.minX.isFinite, local.maxX.isFinite, local.minY.isFinite, local.maxY.isFinite else { continue }
            // Clamp in CGFloat space first so a huge rect cannot trap in Int(_:).
            let ax0 = Int(min(CGFloat(w), max(0, floor(local.minX * sx)))), ax1 = Int(min(CGFloat(w), max(0, ceil(local.maxX * sx))))
            let ay0 = Int(min(CGFloat(h), max(0, floor(local.minY * sy)))), ay1 = Int(min(CGFloat(h), max(0, ceil(local.maxY * sy))))
            guard ax1 > ax0, ay1 > ay0 else { continue }
            for y in ay0 ..< ay1 { for x in ax0 ..< ax1 { mask[y * w + x] = 0 } }
        }
        // 3) keep the object: drop specks and thin border artefacts (grid lines, frame edges)
        mask = keepMainComponents(mask, w: w, h: h)
        // 4) fill interior holes (object regions that match the background colour)
        mask = fillHoles(mask, w: w, h: h)

        // 5) tight bbox + margin, alpha = mask
        var x0 = w, x1 = -1, y0 = h, y1 = -1
        for y in 0 ..< h { for x in 0 ..< w where mask[y * w + x] != 0 { x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) } }
        let minArea = max(1, Int(64 * sx * sy))
        guard x1 >= x0, y1 >= y0, (x1 - x0 + 1) * (y1 - y0 + 1) >= minArea else { return nil }
        let pad = max(2, Int(Double(max(x1 - x0, y1 - y0)) * 0.04))
        let bx0 = max(0, x0 - pad), by0 = max(0, y0 - pad), bx1 = min(w - 1, x1 + pad), by1 = min(h - 1, y1 + pad)
        if w == cell.width && h == cell.height {
            px.applyMask(mask)
            return px.image(x0: bx0, y0: by0, x1: bx1, y1: by1)
        }
        // The analysis buffer was downscaled: map the padded box back to the original cell and
        // take the final pixels from it (capped at 2048 px so the output buffer stays bounded).
        let ox0 = max(0, Int(floor(CGFloat(bx0) / sx)))
        let oy0 = max(0, Int(floor(CGFloat(by0) / sy)))
        let ox1 = min(cell.width - 1, Int(ceil(CGFloat(bx1 + 1) / sx)) - 1)
        let oy1 = min(cell.height - 1, Int(ceil(CGFloat(by1 + 1) / sy)) - 1)
        guard ox1 >= ox0, oy1 >= oy0 else { return nil }
        let finalRect = CGRect(x: ox0, y: oy0, width: ox1 - ox0 + 1, height: oy1 - oy0 + 1)
        guard let finalCell = cell.cropping(to: finalRect),
              let capped = downscaled(finalCell, maxSide: 2048), var out = RGBA8(capped) else { return nil }
        let fw = out.w, fh = out.h
        let cw = ox1 - ox0 + 1, ch = oy1 - oy0 + 1
        var outMask = [UInt8](repeating: 0, count: fw * fh)
        for y in 0 ..< fh {
            let fy = min(CGFloat(h - 1), max(0, (CGFloat(oy0) + (CGFloat(y) + 0.5) * CGFloat(ch) / CGFloat(fh)) * sy - 0.5))
            let my0 = Int(fy), my1 = min(h - 1, my0 + 1), ty = Double(fy - CGFloat(my0))
            for x in 0 ..< fw {
                let fx = min(CGFloat(w - 1), max(0, (CGFloat(ox0) + (CGFloat(x) + 0.5) * CGFloat(cw) / CGFloat(fw)) * sx - 0.5))
                let mx0 = Int(fx), mx1 = min(w - 1, mx0 + 1), tx = Double(fx - CGFloat(mx0))
                let top = Double(mask[my0 * w + mx0]) + (Double(mask[my0 * w + mx1]) - Double(mask[my0 * w + mx0])) * tx
                let bot = Double(mask[my1 * w + mx0]) + (Double(mask[my1 * w + mx1]) - Double(mask[my1 * w + mx0])) * tx
                if top + (bot - top) * ty > 0.5 { outMask[y * fw + x] = 1 }
            }
        }
        out.applyMask(outMask)
        return out.image(x0: 0, y0: 0, x1: fw - 1, y1: fh - 1)
    }

    /// Downscale to at most `maxSide` pixels on the longest side; returns the image unchanged when
    /// it already fits (or nil when a context cannot be created).
    static func downscaled(_ img: CGImage, maxSide: Int) -> CGImage? {
        let longest = max(img.width, img.height)
        guard longest > maxSide else { return img }
        let scale = CGFloat(maxSide) / CGFloat(longest)
        let w = max(1, Int((CGFloat(img.width) * scale).rounded()))
        let h = max(1, Int((CGFloat(img.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// One-call split used by the CLI: layout (or guess) → OCR → order (explicit, else OCR) → extract.
    /// `isCancelled` is polled between cells (throws `CancellationError`).
    public static func split(image: CGImage, layout: SheetLayout? = nil, order: [ViewSlot?]? = nil,
                             ocr: Bool = true, isCancelled: () -> Bool = { false }) throws -> SheetSplit {
        let lay = layout ?? SheetLayout.guess(width: image.width, height: image.height)
        let (cells, labels) = detect(image: image, layout: lay, ocr: ocr)
        var warnings: [String] = []
        let assigned: [ViewSlot?]
        if let order {
            assigned = order
        } else {
            let det = cells.map(\.detectedSlot)
            let detStr = det.enumerated().map { "cell \($0.offset + 1): \($0.element?.name ?? "?")" }.joined(separator: ", ")
            guard det.allSatisfy({ $0 != nil }) else { throw SheetError.orderNeeded(detected: detStr) }
            assigned = det
            warnings.append("view order from OCR labels: \(detStr)")
        }
        // Only erase view labels ("FRONT", "Left side"): other text may be printed on the object.
        let textRects = labels.filter { $0.slot != nil }.map(\.rect)
        var views: [ViewImage] = []
        for (i, cell) in cells.enumerated() {
            if isCancelled() { throw CancellationError() }
            guard i < assigned.count, let slot = assigned[i] else { continue }
            guard let img = extract(from: image, crop: cell.rect, excluding: textRects) else {
                throw SheetError.emptyCell(i)
            }
            views.append(ViewImage(slot: slot, image: img))
        }
        if isCancelled() { throw CancellationError() }
        return SheetSplit(layout: lay, cells: cells, labels: labels, views: views, warnings: warnings)
    }

    // MARK: mask helpers

    /// Keep connected components (4-neighbour) with area ≥ 4% of the largest. Components touching
    /// the crop edge are dropped when they are line-like (fill ratio < 15% of their bbox: grid lines,
    /// cell frames) or small (< 25% of the largest: a neighbour's sliver).
    static func keepMainComponents(_ m: [UInt8], w: Int, h: Int) -> [UInt8] {
        var label = [Int32](repeating: 0, count: w * h)
        var areas: [Int] = [0], touches: [Bool] = [false], fills: [Double] = [1]
        var boxes: [(x0: Int, y0: Int, x1: Int, y1: Int)] = [(0, 0, 0, 0)]
        var stack: [Int] = []
        var next: Int32 = 0
        for s in 0 ..< w * h where m[s] != 0 && label[s] == 0 {
            next += 1
            var area = 0, edge = false
            var bx0 = w, bx1 = 0, by0 = h, by1 = 0
            label[s] = next; stack.append(s)
            while let p = stack.popLast() {
                area += 1
                let x = p % w, y = p / w
                bx0 = min(bx0, x); bx1 = max(bx1, x); by0 = min(by0, y); by1 = max(by1, y)
                if x == 0 || y == 0 || x == w - 1 || y == h - 1 { edge = true }
                if x > 0, m[p - 1] != 0, label[p - 1] == 0 { label[p - 1] = next; stack.append(p - 1) }
                if x < w - 1, m[p + 1] != 0, label[p + 1] == 0 { label[p + 1] = next; stack.append(p + 1) }
                if y > 0, m[p - w] != 0, label[p - w] == 0 { label[p - w] = next; stack.append(p - w) }
                if y < h - 1, m[p + w] != 0, label[p + w] == 0 { label[p + w] = next; stack.append(p + w) }
            }
            areas.append(area); touches.append(edge); boxes.append((bx0, by0, bx1, by1))
            fills.append(Double(area) / Double((bx1 - bx0 + 1) * (by1 - by0 + 1)))
        }
        // A frame line / cell border: a thin hollow component (fill < 0.15) that touches the crop
        // edge or encloses another, solid component (a frame inset from the cell edge). A thin
        // object (a stick figure) encloses nothing and is kept. Hole filling would otherwise
        // flood the whole frame interior.
        func encloses(_ i: Int) -> Bool {
            areas.indices.contains { j in
                j > 0 && j != i && fills[j] >= 0.15
                    && boxes[j].x0 > boxes[i].x0 && boxes[j].x1 < boxes[i].x1
                    && boxes[j].y0 > boxes[i].y0 && boxes[j].y1 < boxes[i].y1
            }
        }
        let isFrame = areas.indices.map { i in i > 0 && fills[i] < 0.15 && (touches[i] || encloses(i)) }
        // "largest" = the largest component that isn't a frame
        let solid = areas.indices.filter { $0 > 0 && !isFrame[$0] }
        guard let largest = solid.map({ areas[$0] }).max(), largest > 0 else { return [UInt8](repeating: 0, count: w * h) }
        let keep = areas.indices.map { i -> Bool in
            guard i > 0, areas[i] >= largest * 4 / 100, !isFrame[i] else { return false }
            if touches[i] && areas[i] < largest / 4 { return false }
            return true
        }
        return label.map { keep[Int($0)] ? 1 : 0 }
    }

    /// Background = everything 4-connected to the crop border through mask==0; the rest is object.
    static func fillHoles(_ m: [UInt8], w: Int, h: Int) -> [UInt8] {
        var outside = [Bool](repeating: false, count: w * h)
        var stack: [Int] = []
        func seed(_ p: Int) { if m[p] == 0 && !outside[p] { outside[p] = true; stack.append(p) } }
        for x in 0 ..< w { seed(x); seed((h - 1) * w + x) }
        for y in 0 ..< h { seed(y * w); seed(y * w + w - 1) }
        while let p = stack.popLast() {
            let x = p % w, y = p / w
            if x > 0 { seed(p - 1) }
            if x < w - 1 { seed(p + 1) }
            if y > 0 { seed(p - w) }
            if y < h - 1 { seed(p + w) }
        }
        return outside.map { $0 ? 0 : 1 }
    }

    #if canImport(Vision)
    /// Vision foreground-instance mask (macOS 14+) resampled to w×h, 0/1.
    static func visionMask(_ image: CGImage, w: Int, h: Int) -> [UInt8]? {
        guard #available(macOS 14.0, iOS 17.0, *) else { return nil }
        let req = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([req])) != nil, let obs = req.results?.first,
              let buf = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler)
        else { return nil }
        CVPixelBufferLockBaseAddress(buf, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buf, .readOnly) }
        let bw = CVPixelBufferGetWidth(buf), bh = CVPixelBufferGetHeight(buf)
        let stride = CVPixelBufferGetBytesPerRow(buf) / MemoryLayout<Float32>.size
        guard let base = CVPixelBufferGetBaseAddress(buf)?.assumingMemoryBound(to: Float32.self) else { return nil }
        var out = [UInt8](repeating: 0, count: w * h)
        for y in 0 ..< h {
            let sy = min(bh - 1, y * bh / h)
            for x in 0 ..< w where base[sy * stride + min(bw - 1, x * bw / w)] > 0.5 { out[y * w + x] = 1 }
        }
        return out
    }
    #else
    static func visionMask(_ image: CGImage, w: Int, h: Int) -> [UInt8]? { nil }
    #endif
}

/// Straight-alpha RGBA8 pixel buffer of a CGImage (top-left origin).
struct RGBA8 {
    var px: [UInt8]
    let w: Int, h: Int

    init?(_ img: CGImage) {
        let w = img.width, h = img.height
        guard w > 0, h > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        // The context may only use the buffer's pointer inside withUnsafeMutableBytes.
        let drawn = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        for i in 0 ..< w * h {                                   // un-premultiply
            let a = Int(buf[i * 4 + 3])
            if a > 0 && a < 255 {
                for c in 0 ..< 3 { buf[i * 4 + c] = UInt8(min(255, Int(buf[i * 4 + c]) * 255 / a)) }
            }
        }
        self.w = w; self.h = h
        px = buf
    }

    var hasTransparency: Bool {
        var n = 0
        for i in Swift.stride(from: 3, to: px.count, by: 4) where px[i] < 128 { n += 1; if n > (w * h) / 100 { return true } }
        return false
    }

    func alphaMask(threshold: UInt8) -> [UInt8] {
        (0 ..< w * h).map { px[$0 * 4 + 3] >= threshold ? 1 : 0 }
    }

    /// Median colour of a ring 3% wide around the crop + fraction of ring pixels close to it.
    func borderBackground() -> (bg: (Int, Int, Int), uniform: Double) {
        let ring = max(1, min(w, h) * 3 / 100)
        var rs: [Int] = [], gs: [Int] = [], bs: [Int] = []
        for y in 0 ..< h {
            for x in 0 ..< w where x < ring || y < ring || x >= w - ring || y >= h - ring {
                let i = (y * w + x) * 4
                rs.append(Int(px[i])); gs.append(Int(px[i + 1])); bs.append(Int(px[i + 2]))
            }
        }
        func med(_ a: [Int]) -> Int { let s = a.sorted(); return s.isEmpty ? 255 : s[s.count / 2] }
        let bg = (med(rs), med(gs), med(bs))
        var close = 0
        for k in rs.indices where abs(rs[k] - bg.0) + abs(gs[k] - bg.1) + abs(bs[k] - bg.2) < 36 { close += 1 }
        return (bg, Double(close) / Double(max(rs.count, 1)))
    }

    func colorKeyMask(bg: (Int, Int, Int), threshold: Int) -> [UInt8] {
        (0 ..< w * h).map { p in
            let i = p * 4
            let d = max(abs(Int(px[i]) - bg.0), abs(Int(px[i + 1]) - bg.1), abs(Int(px[i + 2]) - bg.2))
            return d > threshold ? 1 : 0
        }
    }

    mutating func applyMask(_ m: [UInt8]) {
        for p in 0 ..< w * h where m[p] == 0 { px[p * 4 + 3] = 0 }
    }

    /// Crop [x0...x1]×[y0...y1] to a straight-alpha CGImage.
    func image(x0: Int, y0: Int, x1: Int, y1: Int) -> CGImage? {
        let cw = x1 - x0 + 1, ch = y1 - y0 + 1
        var out = [UInt8](repeating: 0, count: cw * ch * 4)
        for y in 0 ..< ch {
            for x in 0 ..< cw {
                let s = ((y0 + y) * w + (x0 + x)) * 4, d = (y * cw + x) * 4
                let a = Int(px[s + 3])
                out[d] = UInt8(Int(px[s]) * a / 255); out[d + 1] = UInt8(Int(px[s + 1]) * a / 255)
                out[d + 2] = UInt8(Int(px[s + 2]) * a / 255); out[d + 3] = UInt8(a)   // premultiplied
            }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(width: cw, height: ch, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: cw * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
