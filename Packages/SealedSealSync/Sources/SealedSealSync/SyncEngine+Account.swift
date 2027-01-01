import Foundation
import SealedSealStorage

/// The first step of a cycle: whether the account and the zones are still those the vault belongs to.
extension SyncEngine {
    func checkAccount() async throws -> Bool {
        let cloud = cloud
        let account = try await request { try await cloud.accountID() }
        guard let known = try await store.account() else {
            try await store.bindAccount(account)
            return true
        }
        if known != account { await stopSync(.otherAccount) }
        return known == account
    }

    func checkZones() async throws -> Bool {
        let cloud = cloud
        var found = try await request { try await cloud.zoneIDs() }
        let known = try await store.zoneIDs()
        if known.isEmpty {
            let missing = Set(CloudZone.allCases).subtracting(found.keys)
            if !missing.isEmpty {
                try await request { try await cloud.createZones(missing) }
                found = try await request { try await cloud.zoneIDs() }
            }
            guard found.count == CloudZone.allCases.count else { throw CloudError.zoneMissing }
            // Before anything of another vault is received.
            let record = try await request { try await cloud.record(SyncStore.headerName, in: .catalog) }
            if let record, try await CloudVault.decodedHeader(record).vaultID != store.vaultID() {
                throw StorageError.wrongVaultKey
            }
            try await store.startSync(in: found, sendsHeader: record == nil)
            return true
        }
        let lost = CloudZone.allCases.filter { found[$0] == nil || found[$0] != known[$0] }
        guard !lost.isEmpty else { return true }
        if found.count < CloudZone.allCases.count {
            await stopSync(.removedFromCloud)
            // Repeating it changes nothing.
            for zone in lost { try await store.zoneLost(zone) }
            return false
        }
        return try await adopt(found, insteadOf: lost)
    }

    /// The user has decided on another device to upload the vault again, or on this one, so nobody is asked. This device
    /// adds what it has.
    private func adopt(_ found: [CloudZone: Data], insteadOf lost: [CloudZone]) async throws -> Bool {
        let cloud = cloud
        mayTransfer = false
        cancelRest()
        cancelUploads()
        cancelDownloads(because: CloudError.zoneMissing)
        await cancelHandovers()
        // What they still confirm belongs to the old zones.
        while let task = rest ?? uploads ?? downloads { await task.value }
        try await store.suspendConfirmations()
        for zone in lost { try await store.zoneLost(zone) }
        let record = try await request { try await cloud.record(SyncStore.headerName, in: .catalog) }
        if let record, try await CloudVault.decodedHeader(record).vaultID != store.vaultID() {
            await stopSync(.otherVault)
            return false
        }
        try await store.adoptZones(found)
        cycleSuspensions = try await store.suspensions
        return true
    }
}
