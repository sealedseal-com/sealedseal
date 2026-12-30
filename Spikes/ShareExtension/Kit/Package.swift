// swift-tools-version: 6.2
import PackageDescription

// Throwaway prototype, see docs/spikes/share-extension.md.
// The logic without the system frameworks of an extension, so that it can be tested.
let package = Package(
    name: "ShareSpikeKit",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: [.library(name: "ShareSpikeKit", targets: ["ShareSpikeKit"])],
    targets: [
        .target(name: "ShareSpikeKit"),
        .testTarget(name: "ShareSpikeKitTests", dependencies: ["ShareSpikeKit"]),
    ]
)
