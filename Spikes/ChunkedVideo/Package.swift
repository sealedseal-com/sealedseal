// swift-tools-version: 6.2
import PackageDescription

// Throwaway prototype of phase 0 (issue #6). Nothing in Packages/ or Apps/ may depend on it.
let package = Package(
    name: "ChunkedVideo",
    platforms: [.macOS(.v26)],
    targets: [
        .target(name: "ChunkedVideoKit"),
        .executableTarget(name: "chunked-video", dependencies: ["ChunkedVideoKit"]),
        .testTarget(name: "ChunkedVideoKitTests", dependencies: ["ChunkedVideoKit"]),
    ],
    swiftLanguageModes: [.v5]
)
