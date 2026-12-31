import SealedSealSync

/// The rest of `SyncTarget`: what only passes on to the engine.
extension StoredVaultService {
    public func networkReturned() async { await engine?.networkReturned() }

    public func networkChanged(to network: NetworkKind) async {
        self.network = network
        await engine?.networkChanged(to: network)
    }

    public func resumeTransfers() async { await engine?.resumeTransfers() }

    public func waitUntilIdle() async { await engine?.waitUntilIdle() }
}
