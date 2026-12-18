import Foundation
import CoreGraphics
import ImageIO
import Hy3DMLX

/// App-side bridge to the engine's `ImageSheet` (grid + Apple Vision OCR + background/label
/// removal). Runs off the main thread; OCR results are cached per sheet file.
enum SheetSplitter {
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var labelCache: [String: [SheetLabel]] = [:]

    static func loadCGImage(_ url: URL) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    static func labels(for url: URL, image: CGImage) -> [SheetLabel] {
        cacheLock.lock()
        if let hit = labelCache[url.path] { cacheLock.unlock(); return hit }
        cacheLock.unlock()
        let found = ImageSheet.recognizeLabels(in: image)
        cacheLock.lock(); labelCache[url.path] = found; cacheLock.unlock()
        return found
    }

    static func guessGrid(_ image: CGImage) -> SheetGrid {
        SheetGrid(rawValue: SheetLayout.guess(width: image.width, height: image.height).rawValue) ?? .grid2x2
    }

    /// Grid cells for `grid`, with views assigned from OCR labels when they are unambiguous.
    /// Cells without a detected label stay unassigned: sheets don't share one view order, so
    /// the user confirms those.
    static func initialRegions(url: URL, image: CGImage, grid: SheetGrid, ocr: Bool) -> [SheetRegion] {
        let layout = SheetLayout(rawValue: grid.rawValue) ?? .grid2x2
        let rects = ImageSheet.cells(for: layout, width: image.width, height: image.height)
        let labels = ocr ? self.labels(for: url, image: image) : []
        var regions = rects.enumerated().map { i, r in
            SheetRegion(id: i, x: r.minX, y: r.minY, width: r.width, height: r.height, sideRaw: nil, detectedText: nil)
        }
        for i in regions.indices {
            let inCell = labels.filter { $0.slot != nil && regions[i].rect.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }
            let slots = Set(inCell.compactMap(\.slot))
            if slots.count == 1, let slot = slots.first {
                regions[i].side = ViewSide.allCases[slot.rawValue]
                regions[i].detectedText = inCell.first?.text
            }
        }
        // a view detected twice is ambiguous → leave both for the user
        let counts = Dictionary(grouping: regions.compactMap(\.side), by: { $0 }).mapValues(\.count)
        for i in regions.indices where (regions[i].side.map { counts[$0] ?? 0 } ?? 0) > 1 {
            regions[i].side = nil
        }
        return regions
    }

    /// Extract every assigned region to a cut-out PNG (labels, margins and background removed).
    static func extract(url: URL, image: CGImage, regions: [SheetRegion]) -> [ViewSide: Data] {
        let textRects = labels(for: url, image: image).map(\.rect)
        var out: [ViewSide: Data] = [:]
        for r in regions {
            guard let side = r.side,
                  let cut = ImageSheet.extract(from: image, crop: r.rect, excluding: textRects),
                  let png = BackgroundRemover.pngData(cut) else { continue }
            out[side] = png
        }
        return out
    }
}
