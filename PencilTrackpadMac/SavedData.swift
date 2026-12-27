import Foundation

/// Everything the app, or macOS on its behalf, may have saved in ~/Library.
/// Used by Uninstall. Kept free of UI code so it can be tested.
enum SavedData {
    /// Files and folders named after `bundleID`, plus crash reports for `appName`.
    static func files(in library: URL, bundleID: String, appName: String) -> [URL] {
        let byID = ["Preferences", "Preferences/ByHost", "Caches", "HTTPStorages", "Cookies", "WebKit",
                    "Application Support", "Saved Application State"]
        let byName = ["Logs/DiagnosticReports", "Logs/DiagnosticReports/Retired", "Application Support/CrashReporter"]
        return byID.flatMap { folder in
            contents(of: library.appendingPathComponent(folder)).filter { url in
                url.lastPathComponent == bundleID || url.lastPathComponent.hasPrefix(bundleID + ".")
            }
        } + byName.flatMap { folder in
            contents(of: library.appendingPathComponent(folder)).filter { url in
                url.lastPathComponent.hasPrefix(appName + "-") || url.lastPathComponent.hasPrefix(appName + "_")
            }
        }
    }

    static func erase(bundleID: String, appName: String) {
        let defaults = UserDefaults.standard
        defaults.synchronize()          // changes not yet saved could otherwise survive the removal
        for key in (defaults.persistentDomain(forName: bundleID) ?? [:]).keys { defaults.removeObject(forKey: key) }
        defaults.synchronize()
        defaults.removePersistentDomain(forName: bundleID)
        defaults.synchronize()
        guard let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first else { return }
        for url in files(in: library, bundleID: bundleID, appName: appName) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func contents(of folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }
}
