// swift-tools-version: 5.9
import PackageDescription

// Only for running the tests: `swift test`.
// Build the apps from PencilTrackpad.xcodeproj.
let package = Package(
    name: "PencilTrackpadTests",
    platforms: [.macOS(.v13)],
    targets: [
        .target(
            name: "MacLogic",
            path: "PencilTrackpadMac",
            exclude: ["Agent.swift", "Assets.xcassets", "Mouse.swift", "PencilTrackpadMacApp.swift", "Usbmux.swift"],
            sources: ["Pairing.swift", "SavedData.swift"]
        ),
        .target(
            name: "PathSmoothing",
            path: "PencilTrackpad",
            exclude: ["Assets.xcassets", "MacLink.swift", "PencilTrackpadApp.swift", "TrackpadView.swift"],
            sources: ["PathSmoothing.swift"]
        ),
        .testTarget(name: "PathSmoothingTests", dependencies: ["PathSmoothing"], path: "Tests/PathSmoothingTests"),
        .testTarget(name: "PairingTests", dependencies: ["MacLogic"], path: "Tests/PairingTests"),
        .testTarget(name: "SavedDataTests", dependencies: ["MacLogic"], path: "Tests/SavedDataTests"),
    ]
)
