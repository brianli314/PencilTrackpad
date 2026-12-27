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
        removeEmptyPreferences(bundleID: bundleID,
                               file: library.appendingPathComponent("Preferences/\(bundleID).plist"))
    }

    /// macOS can write the preferences file back, empty, after the app has quit.
    /// This leaves a small script running for 10 seconds to remove it. A file with
    /// settings in it is left alone, in case another copy of the app was opened.
    private static func removeEmptyPreferences(bundleID: String, file: URL) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", cleanupScript, "sh", bundleID, file.path]
        try? task.run()
    }

    static let cleanupScript = """
        for i in 1 2 3 4 5; do
            sleep 2
            [ -z "$(defaults read "$1" 2>/dev/null | tr -d '{}[:space:]')" ] && rm -f "$2"
        done
        """

    private static func contents(of folder: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
    }
}
