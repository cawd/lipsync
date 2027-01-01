// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LipSyncCore",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "LipSyncCore", path: "Shared", exclude: ["LipSync.icon"]),
        .testTarget(name: "LipSyncCoreTests", dependencies: ["LipSyncCore"], path: "Tests"),
        .target(name: "LipSyncUpdates", path: "Mac/Updates"),
        .testTarget(name: "LipSyncUpdatesTests", dependencies: ["LipSyncUpdates"], path: "UpdateTests"),
        .target(name: "LipSyncPhoneCore", path: "Phone/Core"),
        .testTarget(name: "LipSyncPhoneCoreTests", dependencies: ["LipSyncPhoneCore"], path: "CoreTests")
    ]
)
