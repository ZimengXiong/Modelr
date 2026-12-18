import Foundation

/// Where Modelr keeps its data. The release app uses `Application Support/Modelr`; the
/// development build (bundle id ending in `.dev`) uses `Application Support/Modelr-Dev`, so a
/// dev build never reads or writes the installed app's projects or downloaded models.
/// `MODELR_DATA_DIR` overrides both (tests, headless runs).
enum AppPaths {
    static var dataDirName: String {
        (Bundle.main.bundleIdentifier ?? "").hasSuffix(".dev") ? "Modelr-Dev" : "Modelr"
    }

    static var root: URL {
        if let override = ProcessInfo.processInfo.environment["MODELR_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(dataDirName, isDirectory: true)
    }
}
