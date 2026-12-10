// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "AsyncToolRuntime",
    // Only the platforms CI builds: macOS (swift build / swift test) and iOS (xcodebuild).
    // `Duration` and `Task.sleep(for:)` need iOS 16 / macOS 13; the floor is one release
    // above that so the demo app and the package share a deployment target.
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "AsyncToolRuntime", targets: ["AsyncToolRuntime"]),
    ],
    targets: [
        .target(name: "AsyncToolRuntime"),
        .testTarget(name: "AsyncToolRuntimeTests", dependencies: ["AsyncToolRuntime"]),
    ]
)
