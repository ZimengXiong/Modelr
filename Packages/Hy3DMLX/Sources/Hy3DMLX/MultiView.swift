import Foundation
import CoreGraphics
import MLX

/// Multi-view conditioning for Hunyuan3D-2mv (`DinoImageEncoderMV` + `MVImageProcessorV2`).
///
/// Port of the official reference (hy3dgen/shapegen/models/conditioner.py, preprocessors.py):
///  - every view is preprocessed exactly like a single view (alpha-recenter, border 0.15, white
///    composite, ImageNet normalize at 518), then encoded by the same DINOv2-giant;
///  - a fixed (non-learned) 1-D sin-cos embedding of the view index is added to all 1370 tokens
///    of that view (`view_embed`, 4 positions, hidden 1536 — not stored in the checkpoint);
///  - views are sorted by index and concatenated along the token axis:
///    cond = [1, numViews * 1370, 1536]. The DiT itself is unchanged (cond length is free).
///
/// View indices follow `MVImageProcessorV2.view2idx`:
///   front = 0, left = 1 ("front clockwise 90"), back = 2, right = 3 ("front clockwise 270").
/// Any non-empty subset of the four views is valid (the official pipeline slices the
/// embeddings by `view_idxs`, so partial views keep their true positions).
public enum ViewSlot: Int, CaseIterable, Comparable, Sendable, Codable {
    case front = 0, left = 1, back = 2, right = 3

    public var name: String {
        switch self {
        case .front: return "front"
        case .left: return "left"
        case .back: return "back"
        case .right: return "right"
        }
    }

    public init?(name: String) {
        switch name.lowercased() {
        case "front", "f": self = .front
        case "left", "l": self = .left
        case "back", "b", "rear": self = .back
        case "right", "r": self = .right
        default: return nil
        }
    }

    public static func < (a: ViewSlot, b: ViewSlot) -> Bool { a.rawValue < b.rawValue }
}

/// One conditioning image tagged with the view it shows.
public struct ViewImage {
    public let slot: ViewSlot
    public let image: CGImage
    public init(slot: ViewSlot, image: CGImage) { self.slot = slot; self.image = image }
}

public enum MultiViewError: Error, LocalizedError {
    case noViews
    case duplicateView(ViewSlot)
    case unreadableView(ViewSlot)
    case notMultiViewModel

    public var errorDescription: String? {
        switch self {
        case .noViews: return "Add at least one reference view."
        case .duplicateView(let s): return "The \(s.name) view was assigned more than once."
        case .unreadableView(let s): return "Couldn't preprocess the \(s.name) view (empty or unreadable image)."
        case .notMultiViewModel: return "This checkpoint has no multi-view conditioner; use the Hunyuan3D-2mv model."
        }
    }
}

/// A checkpoint folder that does not hold a Hunyuan3D shape model (wrong folder, truncated file,
/// or a config for another model).
public enum ShapeCheckpointError: Error, LocalizedError {
    case invalid(String, missing: [String])
    public var errorDescription: String? {
        switch self {
        case .invalid(let name, let missing):
            return "\(name) is not a Hunyuan3D shape checkpoint (missing \(missing.prefix(3).joined(separator: ", ")))."
        }
    }
}

public enum ViewEmbedding {
    /// `get_1d_sincos_pos_embed_from_grid(hidden, arange(views))` — computed in float64 exactly
    /// like numpy, returned row-major [views, hidden] as float32 (torch `.float()`).
    /// Layout per row: [sin(pos·ω_0..ω_{D/2-1}), cos(pos·ω_0..ω_{D/2-1})], ω_i = 10000^(-i/(D/2)).
    public static func sincos(hidden: Int, views: Int = 4) -> [Float] {
        precondition(hidden % 2 == 0, "view embedding dim must be even")
        let half = hidden / 2
        var out = [Float](repeating: 0, count: views * hidden)
        for m in 0 ..< views {
            let pos = Double(m)
            for d in 0 ..< half {
                let omega = 1.0 / pow(10000.0, Double(d) / Double(half))
                let a = pos * omega
                out[m * hidden + d] = Float(sin(a))
                out[m * hidden + half + d] = Float(cos(a))
            }
        }
        return out
    }

    /// [1, 1, hidden] embedding row for one view slot.
    public static func row(_ slot: ViewSlot, hidden: Int) -> MLXArray {
        let all = sincos(hidden: hidden, views: ViewSlot.allCases.count)
        let r = Array(all[(slot.rawValue * hidden) ..< ((slot.rawValue + 1) * hidden)])
        return MLXArray(r, [1, 1, hidden])
    }
}

extension DINOv2 {
    /// Encode one view and add its view embedding (cast to the hidden-state dtype, as the
    /// official `view_embed.to(last_hidden_state.dtype)`). pixels NHWC [1,518,518,3].
    public func encodeView(_ pixels: MLXArray, slot: ViewSlot) -> MLXArray {
        let h = self(pixels)                                       // [1,1370,1536]
        return h + ViewEmbedding.row(slot, hidden: h.dim(-1)).asType(h.dtype)
    }

    /// Multi-view conditioning from already-preprocessed pixels, encoded one view at a time
    /// (peak activation memory of a single DINOv2 pass, not numViews×). Views must be unique;
    /// they are sorted by index like the official processor. Returns [1, V*1370, 1536].
    public func encodeViews(_ views: [(slot: ViewSlot, pixels: MLXArray)],
                            isCancelled: () -> Bool = { false }) throws -> MLXArray? {
        guard !views.isEmpty else { throw MultiViewError.noViews }
        var seen = Set<ViewSlot>()
        for v in views where !seen.insert(v.slot).inserted { throw MultiViewError.duplicateView(v.slot) }
        var parts: [MLXArray] = []
        for v in views.sorted(by: { $0.slot < $1.slot }) {
            if isCancelled() { return nil }
            let e = encodeView(v.pixels, slot: v.slot)
            eval(e)                                                 // materialize; drop activations
            parts.append(e)
            MLX.Memory.clearCache()
        }
        return parts.count == 1 ? parts[0] : concatenated(parts, axis: 1)
    }
}
