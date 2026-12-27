import Foundation
import XCTest
@testable import MacLogic

final class SavedDataTests: XCTestCase {
    private let id = "com.example.App"
    private var library = FileManager.default.temporaryDirectory

    override func setUpWithError() throws {
        library = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: library)
    }

    private func create(_ paths: [String]) throws {
        for path in paths {
            let url = library.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: url)
        }
    }

    func testFindsOnlyThisAppsFiles() throws {
        let ours = ["Preferences/com.example.App.plist",
                    "Preferences/ByHost/com.example.App.0A1B.plist",
                    "Caches/com.example.App/Cache.db",
                    "HTTPStorages/com.example.App.binarycookies",
                    "Saved Application State/com.example.App.savedState/data",
                    "Logs/DiagnosticReports/App-2026-12-27.ips",
                    "Application Support/CrashReporter/App_0A1B.plist"]
        let others = ["Preferences/com.example.Application.plist",
                      "Preferences/com.example.plist",
                      "Caches/com.example.AppStore/Cache.db",
                      "Logs/DiagnosticReports/AppStore-2026-12-27.ips",
                      "Logs/DiagnosticReports/Other-App-1.ips"]
        try create(ours + others)

        for url in SavedData.files(in: library, bundleID: id, appName: "App") {
            try FileManager.default.removeItem(at: url)
        }

        for path in ours {
            XCTAssertFalse(FileManager.default.fileExists(atPath: library.appendingPathComponent(path).path), path)
        }
        for path in others {
            XCTAssertTrue(FileManager.default.fileExists(atPath: library.appendingPathComponent(path).path), path)
        }
    }

    func testMissingFoldersAreFine() {
        XCTAssertEqual(SavedData.files(in: library, bundleID: id, appName: "App"), [])
    }
}
