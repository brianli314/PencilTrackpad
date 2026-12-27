// swift-tools-version: 5.9
import PackageDescription

// Only for running the pairing tests: `swift test`.
// Build the apps from PencilTrackpad.xcodeproj.
let package = Package(
    name: "PencilTrackpadTests",
    platforms: [.macOS(.v13)],
    targets: [
        .target(
            name: "Pairing",
            path: "PencilTrackpadMac",
            exclude: ["Agent.swift", "Assets.xcassets", "Mouse.swift", "PencilTrackpadMacApp.swift", "Usbmux.swift"],
            sources: ["Pairing.swift"]
        ),
        .testTarget(name: "PairingTests", dependencies: ["Pairing"], path: "Tests/PairingTests"),
    ]
)
