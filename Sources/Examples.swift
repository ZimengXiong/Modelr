import Foundation

/// Bundled sample input for the "Try Example" buttons (Resources/Examples, see its NOTICE.md).
enum Examples {
    static func url(_ name: String) -> URL? {
        Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Examples")
    }

    /// One image for Single View.
    static var single: URL? { url("front") }

    /// The four views, in import order (front, left, back, right).
    static var views: [URL] {
        ViewSide.allCases.compactMap { url($0.rawValue) }
    }

    /// One labeled 2 × 2 sheet for Image Sheet.
    static var sheet: URL? { url("sheet") }
}
