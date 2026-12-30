// swift-tools-version: 6.0
import PackageDescription

// Connects the interface with the real storage. The interface itself knows only the protocol `VaultService`.
let package = Package(
    name: "SealedSealVault",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "SealedSealVault", targets: ["SealedSealVault"]),
        .library(name: "SealedSealKeychain", targets: ["SealedSealKeychain"]),
    ],
    dependencies: [
        .package(path: "../SealedSealCore"),
        .package(path: "../SealedSealStorage"),
        .package(path: "../SealedSealSync"),
        .package(path: "../SealedSealUI"),
    ],
    targets: [
        // Only reads a key. Linked by the share extension, which must have nothing that could change one.
        .target(name: "SealedSealKeychain", dependencies: ["SealedSealCore"]),
        .target(
            name: "SealedSealVault",
            dependencies: [
                "SealedSealCore", "SealedSealKeychain", "SealedSealStorage", "SealedSealSync", "SealedSealUI",
            ]
        ),
        .testTarget(
            name: "SealedSealVaultTests",
            dependencies: [
                "SealedSealVault", "SealedSealCore", "SealedSealKeychain", "SealedSealStorage", "SealedSealSync",
                "SealedSealUI",
                .product(name: "SealedSealFakeCloud", package: "SealedSealSync"),
            ]
        ),
    ]
)
