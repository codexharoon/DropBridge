// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DropBridge",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "QuickShareKit", targets: ["QuickShareKit"]),
        .executable(name: "DropBridge", targets: ["DropBridge"]),
    ],
    targets: [
        .target(name: "QuickShareKit"),
        .executableTarget(name: "DropBridge", dependencies: ["QuickShareKit"]),
        .executableTarget(name: "FakePhone", dependencies: ["QuickShareKit"]), // for testing only, not part of the app
        .testTarget(name: "QuickShareKitTests", dependencies: ["QuickShareKit"]),
    ],
    swiftLanguageModes: [.v5]
)
