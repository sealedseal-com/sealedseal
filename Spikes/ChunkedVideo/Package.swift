// swift-tools-version: 6.2
import PackageDescription

// Throwaway prototype of phase 0 (issue #6). Nothing in Packages/ or Apps/ may depend on it.
let package = Package(
    name: "ChunkedVideo",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(path: "../../Packages/SealedSealCore"),
        .package(path: "../../Packages/SealedSealStorage"),
        .package(path: "../../Packages/SealedSealSync"),
        .package(path: "../../Packages/SealedSealUI"),
        .package(path: "../../Packages/SealedSealVault"),
    ],
    targets: [
        .target(name: "ChunkedVideoKit"),
        .executableTarget(name: "chunked-video", dependencies: ["ChunkedVideoKit"]),
        // Issue #48: the player of the app instead of the prototype, with the same video and connection.
        .executableTarget(
            name: "player-measurement",
            dependencies: [
                "ChunkedVideoKit", "SealedSealCore", "SealedSealStorage", "SealedSealSync", "SealedSealUI",
                "SealedSealVault", .product(name: "SealedSealFakeCloud", package: "SealedSealSync"),
            ]),
        .testTarget(name: "ChunkedVideoKitTests", dependencies: ["ChunkedVideoKit"]),
    ],
    swiftLanguageModes: [.v5]
)
