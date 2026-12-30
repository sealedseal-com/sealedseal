// swift-tools-version: 6.0
import PackageDescription

// Moves sealed records between iCloud and the storage. It never has the key of the vault.
let package = Package(
    name: "SealedSealSync",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "SealedSealSync", targets: ["SealedSealSync"]),
        // The only code that imports CloudKit.
        .library(name: "SealedSealCloudKit", targets: ["SealedSealCloudKit"]),
        // For tests and previews only.
        .library(name: "SealedSealFakeCloud", targets: ["SealedSealFakeCloud"]),
    ],
    dependencies: [
        .package(path: "../SealedSealCore"),
        .package(path: "../SealedSealStorage"),
    ],
    targets: [
        .target(
            name: "SealedSealSync",
            dependencies: ["SealedSealCore", "SealedSealStorage"]
        ),
        .target(
            name: "SealedSealCloudKit",
            dependencies: ["SealedSealSync", "SealedSealStorage"]
        ),
        .target(
            name: "SealedSealFakeCloud",
            dependencies: ["SealedSealSync", "SealedSealStorage"]
        ),
        .testTarget(
            name: "SealedSealSyncTests",
            dependencies: ["SealedSealSync", "SealedSealCloudKit", "SealedSealFakeCloud", "SealedSealStorage"]
        ),
        .testTarget(
            name: "SealedSealCloudKitTests",
            dependencies: ["SealedSealCloudKit", "SealedSealSync", "SealedSealStorage"]
        ),
    ]
)
