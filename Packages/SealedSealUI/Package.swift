// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SealedSealUI",
    defaultLocalization: "en",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "SealedSealUI", targets: ["SealedSealUI"]),
        .library(name: "SealedSealInMemoryVault", targets: ["SealedSealInMemoryVault"]),
    ],
    dependencies: [
        .package(path: "../SealedSealCore")
    ],
    targets: [
        .target(
            name: "SealedSealUI",
            dependencies: [
                "SealedSealCore", .product(name: "SealedSealDelivery", package: "SealedSealCore"),
            ],
            resources: [.process("Resources")]
        ),
        // A vault that exists only in memory, for tests and previews. It encrypts nothing.
        .target(
            name: "SealedSealInMemoryVault",
            dependencies: ["SealedSealUI", "SealedSealCore"]
        ),
        .testTarget(
            name: "SealedSealUITests",
            dependencies: [
                "SealedSealUI", "SealedSealInMemoryVault", "SealedSealCore",
                .product(name: "SealedSealDelivery", package: "SealedSealCore"),
            ]
        ),
    ]
)
