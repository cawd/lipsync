// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LipSync",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "LipSyncShared", targets: ["LipSyncShared"])
    ],
    targets: [
        .target(name: "LipSyncShared", path: "LipSyncShared"),
        .target(name: "Timeline", path: "LipSyncApp/Timeline"),
        .testTarget(name: "TimelineTests", dependencies: ["Timeline"]),
        .target(name: "LipSyncDecoding", path: "LipSyncApp/Decoding",
                exclude: ["ServerSettingsView.swift"]),
        .testTarget(name: "DecodingTests", dependencies: ["LipSyncDecoding"]),
        .target(name: "KeyboardEditing", path: "LipSyncKeyboard",
                exclude: ["KeyboardViewController.swift", "KeyboardView.swift"],
                sources: ["KeyboardEditing.swift"]),
        .testTarget(name: "KeyboardEditingTests", dependencies: ["KeyboardEditing"]),
        .testTarget(name: "LipSyncSharedTests", dependencies: ["LipSyncShared"])
    ],
    swiftLanguageModes: [.v5]
)
