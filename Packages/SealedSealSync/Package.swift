// swift-tools-version: 6.0
import PackageDescription

// Moves sealed records between iCloud and the storage. It never has the key of the vault.
let package = Package(
    name: "SealedSealSync",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "SealedSealSync", targets: ["SealedSealSync"]),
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
        .testTarget(
            name: "SealedSealSyncTests",
            dependencies: ["SealedSealSync"]
        ),
    ]
)
