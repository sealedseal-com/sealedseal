// swift-tools-version: 6.0
import PackageDescription

// The logic and the sheet of the share extension. It must stay small: it links neither the interface of the app nor the
// sync, and nothing in it can open the vault or change its key.
let package = Package(
    name: "SealedSealShare",
    defaultLocalization: "en",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "SealedSealShare", targets: ["SealedSealShare"])
    ],
    dependencies: [
        .package(path: "../SealedSealCore"),
        .package(path: "../SealedSealStorage"),
        .package(path: "../SealedSealVault"),
    ],
    targets: [
        .target(
            name: "SealedSealShare",
            dependencies: [
                "SealedSealCore", "SealedSealStorage",
                .product(name: "SealedSealDelivery", package: "SealedSealCore"),
                .product(name: "SealedSealKeychain", package: "SealedSealVault"),
            ],
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "SealedSealShareTests",
            dependencies: [
                "SealedSealShare", "SealedSealCore", "SealedSealStorage",
                .product(name: "SealedSealDelivery", package: "SealedSealCore"),
                .product(name: "SealedSealKeychain", package: "SealedSealVault"),
            ]
        ),
    ]
)
