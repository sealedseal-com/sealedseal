import SealedSealCore
import SealedSealStorage

/// The connection of this device.
public enum NetworkKind: Sendable {
    case offline
    /// Only cellular data.
    case cellular
    /// Wi-Fi, also a personal hotspot joined over it, a cable, or anything else.
    case wifi
}

/// Large files wait for Wi-Fi (#239). Only where the system goes on with uploads without the app; it gets the rule with
/// each operation. When the rule changes for a chunk already handed over, its operation is cancelled, and only after the
/// system and iCloud have answered what was sent the rest goes into another one.
extension SyncEngine {
    /// The setting of this device. Applies also to what the system has already got.
    public func setLargeFilesWaitForWiFi(_ wait: Bool) async {
        guard wait != largeFilesWaitForWiFi else { return }
        largeFilesWaitForWiFi = wait
        await uploadRuleChanged()
    }

    /// The user does not want to wait for Wi-Fi with these files. Until their upload is finished, also by another engine.
    public func allowCellular(for ids: [FileID]) async throws {
        try await store.allowCellular(for: ids)
        await uploadRuleChanged()
    }

    public func networkChanged(to network: NetworkKind) {
        let old = publisher.network
        publisher.setNetwork(network)
        if network != .cellular { isRefusedWithoutWiFi = false }
        // Without a connection `networkReturned` follows.
        guard network == .wifi, old == .cellular else { return }
        retry.tryNow()
        if mayTransfer, !hasLeft { startUploads() }
    }

    private func uploadRuleChanged() async {
        guard let files = await showFilesForWiFi() else { return }
        for delivery in deliveries where !matches(delivery, files) { replace(delivery) }
        if mayTransfer, !hasLeft { startUploads() }
    }

    /// The bytes that wait in each file that may be sent only over Wi-Fi, of `ids` or of all.
    func filesForWiFi(among ids: Set<FileID>? = nil) async throws -> [FileID: Int64] {
        guard largeFilesWaitForWiFi, cloud.backgroundUploads != nil else { return [:] }
        return try await store.filesForWiFi(over: configuration.largeFile, among: ids)
    }

    /// Puts them into the state.
    @discardableResult func showFilesForWiFi() async -> [FileID: Int64]? {
        guard let files = try? await filesForWiFi() else { return nil }
        publisher.setFilesForWiFi(files)
        return files
    }

    /// Whether the rule the operation has is that of all its files.
    func matches(_ delivery: Delivery, _ files: [FileID: Int64]) -> Bool {
        delivery.rest.compactMap(\.id).allSatisfy { (files[$0] == nil) == delivery.allowsCellular }
    }

    /// Whoever waits for the operation gets its answer and gives the chunks back.
    func replace(_ delivery: Delivery) {
        delivery.isReplaced = true
        if let handover = delivery.handover { cloud.backgroundUploads?.cancel(handover.operation) }
    }
}

extension Delivery {
    func waitsForWiFi(_ network: NetworkKind) -> Bool { !allowsCellular && !isReplaced && network == .cellular }
}
