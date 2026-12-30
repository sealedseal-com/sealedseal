// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SealedSealStorage",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "SealedSealStorage", targets: ["SealedSealStorage"])
    ],
    dependencies: [
        .package(path: "../SealedSealCore")
    ],
    targets: [
        .target(
            name: "SealedSealStorage",
            dependencies: ["SealedSealCore"]
        ),
        .testTarget(
            name: "SealedSealStorageTests",
            dependencies: ["SealedSealStorage"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
