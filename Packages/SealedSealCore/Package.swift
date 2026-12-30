// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SealedSealCore",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "SealedSealCore", targets: ["SealedSealCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/jedisct1/swift-sodium.git", from: "0.11.0")
    ],
    targets: [
        .target(
            name: "SealedSealCore",
            dependencies: [.product(name: "Sodium", package: "swift-sodium")]
        ),
        .testTarget(
            name: "SealedSealCoreTests",
            dependencies: ["SealedSealCore"],
            resources: [.copy("Vectors")]
        ),
    ]
)
