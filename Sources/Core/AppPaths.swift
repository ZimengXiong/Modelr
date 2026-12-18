import Foundation

/// Where Modelr keeps its data: `Application Support/Modelr`, shared by Debug and Release builds.
/// `MODELR_DATA_DIR` overrides it (tests, headless runs, or a throwaway data set).
enum AppPaths {
    static let dataDirName = "Modelr"

    static var root: URL {
        if let override = ProcessInfo.processInfo.environment["MODELR_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(dataDirName, isDirectory: true)
    }
}
