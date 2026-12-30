// swift-tools-version: 6.2
import PackageDescription

// Throwaway prototype of phase 0, see docs/spikes/cloud-transfer.md.
// The logic of the transfer without CloudKit, so that it can be tested with a fake store.
let package = Package(
    name: "CloudTransferKit",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: [.library(name: "CloudTransferKit", targets: ["CloudTransferKit"])],
    targets: [
        .target(name: "CloudTransferKit"),
        .testTarget(name: "CloudTransferKitTests", dependencies: ["CloudTransferKit"]),
    ]
)
