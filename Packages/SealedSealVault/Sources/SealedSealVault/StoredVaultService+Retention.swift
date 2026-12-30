import Foundation
import SealedSealCore
import SealedSealStorage
import SealedSealUI

/// What stays on this device.
extension StoredVaultService {
    /// How much content of automatic files a synchronized vault keeps on an iPhone or iPad.
    static let mobileCacheLimitBytes: Int64 = 5_000_000_000
    /// With less free space the cache is reduced also below its limit. Far above the reserve at which downloads stop.
    static let minimumFreeBytes: Int64 = 2_000_000_000

    /// Without iCloud everything must stay on the device, and on the Mac it stays there unless the user turned that off.
    /// An iPhone or iPad has no such option, so a synchronized vault releases what was not used for the longest time and
    /// is safely in iCloud.
    static func defaultConfiguration(
        isSynchronized: Bool, isMac: Bool, keepsEverything: Bool = true
    ) -> StorageConfiguration {
        StorageConfiguration(
            cacheLimitBytes: isMac ? CacheLimit.mac : mobileCacheLimitBytes,
            keepEverythingLocal: !isSynchronized || (isMac && keepsEverything),
            minimumFreeBytes: minimumFreeBytes)
    }

    #if os(macOS)
    static let isMac = true
    #else
    static let isMac = false
    #endif

    /// Without `isSynchronized` for the vault stored here. A vault that synchronizes belongs to an account; when that
    /// cannot be told, everything stays.
    func currentConfiguration(isSynchronized: Bool? = nil) -> StorageConfiguration {
        if let configuration { return configuration }
        let isSynchronized = isSynchronized ?? (try? VaultStore.isSynchronized(at: root)) ?? false
        return Self.defaultConfiguration(
            isSynchronized: isSynchronized, isMac: isMac, keepsEverything: keepsEverything)
    }

    /// Also tells the interface, because the viewer releases a file without loading the list again.
    func release(_ id: FileID, in store: VaultStore) async throws -> Int {
        let stayingCount = try await mappingErrors { try await store.release(id) }
        syncStatus.update { $0.cacheVersion += 1 }
        return stayingCount
    }

    public func syncNow() async throws {
        _ = try openStore()
        await engine?.syncNow()
    }

    public func keepsEverythingOnDevice() -> Bool { keepsEverything }

    public func setKeepsEverythingOnDevice(_ keeps: Bool) async throws {
        let store = try openStore()
        let old = keepsEverything
        keepsEverything = keeps
        do { try await store.setConfiguration(currentConfiguration()) } catch {
            keepsEverything = old
            try? await store.setConfiguration(currentConfiguration())
            throw VaultError(mapping: error)
        }
        defaults.set(keeps, forKey: Self.keepsEverythingKey)
        // What is only in iCloud may now be waiting to be downloaded.
        await engine?.vaultChanged()
    }
}

// MARK: Modes

extension StoredVaultService {
    public func setMode(_ mode: SealedSealUI.StorageMode, of id: FileID) async throws {
        let store = try openStore()
        let stored: SealedSealStorage.StorageMode =
            switch mode {
            case .automatic: .automatic
            case .alwaysOffline: .alwaysOffline
            case .alwaysOnline: .alwaysOnline
            }
        try await mappingErrors { try await store.setMode(stored, of: id) }
        // What is only in iCloud now waits to be downloaded.
        await engine?.vaultChanged()
    }

    public func removeFromDevice(_ id: FileID) async throws -> Int {
        let store = try openStore()
        return try await release(id, in: store)
    }
}
