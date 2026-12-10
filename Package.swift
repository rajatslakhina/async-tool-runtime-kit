// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "AsyncToolRuntime",
    // Only the platforms CI builds: macOS (swift build / swift test) and iOS (xcodebuild).
    // `Duration` and `Task.sleep(for:)` need iOS 16 / macOS 13. The floor is set one
    // release higher, to iOS 17 / macOS 14, matching the companion demo app.
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "AsyncToolRuntime", targets: ["AsyncToolRuntime"]),
    ],
    targets: [
        .target(name: "AsyncToolRuntime"),
        .testTarget(name: "AsyncToolRuntimeTests", dependencies: ["AsyncToolRuntime"]),
    ]
)
