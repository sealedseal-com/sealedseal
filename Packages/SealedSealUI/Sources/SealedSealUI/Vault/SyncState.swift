import Foundation
import SealedSealCore

/// The answer to whether iCloud has a vault to join.
public enum CloudVaultState: Sendable, Equatable {
    /// iCloud said that there is none.
    case none
    case found
    /// iCloud could not be asked, so there may be one. Say so before a new vault is created.
    case unknown
    /// Nobody is signed in to iCloud, or this build works without it.
    case noAccount
}

/// How much content that is safely in iCloud stays on a device that does not keep everything. Decided by the owner.
public enum CacheLimit {
    public static let mac: Int64 = 20_000_000_000
}

/// What the sync is doing.
public struct SyncState: Sendable, Equatable {
    public enum Phase: Sendable {
        /// The vault is not synchronized, or was not unlocked since the start of the app.
        case off
        case idle, fetching, applying, sending
    }

    /// Why changes wait. Nothing is lost meanwhile.
    public enum Pause: Sendable {
        case offline
        /// iCloud has been asking to wait for more than a minute.
        case busy
        /// Only uploads are paused.
        case storageFull
        /// Not enough free space on this device. Only downloads are paused.
        case deviceFull
        case noAccount
        /// The vault belongs to another account. Nothing is sent or received.
        case otherAccount
        /// The account already has another vault, so this one stays only on this device.
        case otherVault
        /// The vault or a part of it is no longer in iCloud. Only the user decides what happens next.
        case removedFromCloud
    }

    public var phase = Phase.off
    public var pause: Pause?
    /// What went wrong in the last cycle and is tried again in the next one.
    public var failure: VaultError?
    /// How many items have arrived, while a vault that was just joined loads its catalog. Until the end, items whose
    /// folder has not arrived yet are not shown.
    public var loadedItems: Int?
    /// Changes of the catalog that wait to be sent.
    public var waitingChanges = 0
    /// Content that waits to be sent.
    public var waitingBytes: Int64 = 0
    /// Files being uploaded, in percent.
    public var progress: [FileID: Int] = [:]
    /// Grows whenever another device changed the catalog, so that the interface reads it again.
    public var catalogVersion = 0

    public init() {}
}
