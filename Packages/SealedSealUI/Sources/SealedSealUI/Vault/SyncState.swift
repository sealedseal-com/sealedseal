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
    /// Files with more bytes wait for Wi-Fi on iPhone and iPad. Decided by the owner.
    public static let largeFile: Int64 = 50_000_000

    public enum Phase: Sendable {
        /// The vault is not synchronized, or was not unlocked since the start of the app.
        case off
        case idle, fetching, applying, sending
    }

    /// Why changes wait. Nothing is lost meanwhile.
    public enum Pause: Sendable {
        case offline
        /// Nothing has moved for a while although there is no error. The transfers are repeated.
        case stalled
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

    /// What the user should know about the password and the recovery key. While the vault has one, the password and the
    /// recovery key that last worked on this device still do, except after `.refused`.
    public enum KeyNotice: Sendable {
        /// The change made here may not be in iCloud yet: "Keep the old key too until this device is online again."
        case unconfirmed
        /// The change made here is not valid, because another device made one earlier.
        case refused
        /// Another device changed them. This device takes the change over at the first unlock with what is valid there.
        case changedElsewhere
        /// Other devices could not join or unlock with what iCloud has. A change made here repairs it.
        case damagedInCloud
        /// Changed by a newer version of the app.
        case newerVersion
    }

    public var phase = Phase.off
    public var pause: Pause?
    /// With `.busy`, when the next attempt comes.
    public var retryAt: Date?
    /// The system ended the upload while the app was in the background. It goes on after the return.
    public var wasInterrupted = false
    /// What went wrong in the last cycle and is tried again in the next one.
    public var failure: VaultError?
    public var keyNotice: KeyNotice?
    /// How many items have arrived, while a vault that was just joined loads its catalog. Until the end, items whose
    /// folder has not arrived yet are not shown.
    public var loadedItems: Int?
    /// When iCloud last had nothing that the open vault does not show, to about 20 seconds. `nil` until that is known after
    /// an unlock.
    public var checkedAt: Date?
    /// Items received from iCloud that this version of the app cannot read or store.
    public var unreadableItems = 0
    /// Items shown nowhere yet, because their folder has not arrived.
    public var itemsWithoutFolder = 0
    /// iCloud does not tell this device about changes, so it only asks for them.
    public var lacksNotifications = false
    /// All content of a file is in iCloud, but not yet the message for the other devices.
    public var hasFilesToFinish = false
    /// Changes of the catalog that wait to be sent.
    public var waitingChanges = 0
    /// Content that waits to be sent.
    public var waitingBytes: Int64 = 0
    /// Large files that wait for Wi-Fi, because there is only cellular data now.
    public var waitingForWiFi: Set<FileID> = []
    /// How much of `waitingBytes` they have.
    public var wifiBytes: Int64 = 0
    /// How many times the user added files or did something else that may upload a lot.
    public var transferRequests = 0
    /// The system has got everything that waits to be uploaded and goes on with it without the app.
    public var isHandedOver = false
    /// Files being uploaded, in percent.
    public var progress: [FileID: Int] = [:]
    /// Files being downloaded to be kept on this device, in percent.
    public var downloadProgress: [FileID: Int] = [:]
    /// Files that other devices are uploading, with the sealed bytes iCloud has. They are no transfers of this device.
    public var uploadsElsewhere: [FileID: Int64] = [:]
    /// Files whose transfer, also by another device, has moved a short while ago. The others stand.
    public var moving: Set<FileID> = []
    /// `moving`, but nothing while the sync says that everything waits, because the last progress may be from before that.
    public var transferring: Set<FileID> {
        switch pause {
        case .offline, .noAccount, .otherAccount, .otherVault, .removedFromCloud: []
        case .stalled, .busy, .storageFull, .deviceFull, nil: moving
        }
    }
    /// Grows whenever another device changed the catalog, so that the interface reads it again.
    public var catalogVersion = 0
    /// Grows whenever thumbnails arrived, which is after the items they belong to.
    public var thumbnailVersion = 0
    /// Grows whenever a thumbnail was replaced by one chosen on another device.
    public var replacedThumbnailVersion = 0
    /// Grows whenever a part of a file was downloaded, so that its status and the size on this device are read again.
    public var contentVersion = 0
    /// Grows whenever content was removed from this device, by the user or to fit the limit of the cache.
    public var cacheVersion = 0

    public init() {}
}
