import SealedSealCore
import SealedSealSync
import SealedSealUI

/// The rest of `SyncTarget`: what only passes on to the engine.
extension StoredVaultService {
    public func networkReturned() async { await engine?.networkReturned() }

    public func setVisible(_ isVisible: Bool) async {
        self.isVisible = isVisible
        await engine?.setVisible(isVisible)
    }

    public func setRegistered(_ isRegistered: Bool) async {
        self.isRegistered = isRegistered
        await engine?.setRegistered(isRegistered)
    }

    public func isAllHandedOver() async throws -> Bool { try await engine?.isAllHandedOver() ?? false }

    public func sendChanges() async { await engine?.sendChanges() }

    public func networkChanged(to network: NetworkKind) async {
        self.network = network
        await engine?.networkChanged(to: network)
    }

    public func resumeTransfers() async { await engine?.resumeTransfers() }

    public func waitUntilIdle() async { await engine?.waitUntilIdle() }
}

// MARK: - Wi-Fi

extension StoredVaultService {
    static let wifiKey = "largeFilesWaitForWiFi"

    var syncConfiguration: SyncConfiguration {
        var configuration = SyncConfiguration()
        configuration.largeFilesWaitForWiFi = waitsForWiFi
        return configuration
    }

    public func largeFilesWaitForWiFi() async -> Bool? { isMac ? nil : waitsForWiFi }

    public func setLargeFilesWaitForWiFi(_ wait: Bool) async {
        guard !isMac else { return }
        waitsForWiFi = wait
        defaults.set(wait, forKey: Self.wifiKey)
        await engine?.setLargeFilesWaitForWiFi(wait)
    }

    public func uploadOverCellular(_ ids: [FileID]) async throws {
        _ = try openStore()
        try await mappingErrors { [engine] in try await engine?.allowCellular(for: ids) }
    }
}
