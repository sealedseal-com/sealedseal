// swift-tools-version: 6.0
import PackageDescription

// Connects the interface with the real storage. The interface itself knows only the protocol `VaultService`.
let package = Package(
    name: "SealedSealVault",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "SealedSealVault", targets: ["SealedSealVault"])
    ],
    dependencies: [
        .package(path: "../SealedSealCore"),
        .package(path: "../SealedSealStorage"),
        .package(path: "../SealedSealSync"),
        .package(path: "../SealedSealUI"),
    ],
    targets: [
        .target(
            name: "SealedSealVault",
            dependencies: ["SealedSealCore", "SealedSealStorage", "SealedSealSync", "SealedSealUI"]
        ),
        .testTarget(
            name: "SealedSealVaultTests",
            dependencies: [
                "SealedSealVault", "SealedSealCore", "SealedSealStorage", "SealedSealSync", "SealedSealUI",
                .product(name: "SealedSealFakeCloud", package: "SealedSealSync"),
            ]
        ),
    ]
)
