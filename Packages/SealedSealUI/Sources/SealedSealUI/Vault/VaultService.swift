import CoreGraphics
import Foundation
import SealedSealCore

/// Everything the interface needs from the vault. The interface never touches storage or keys directly.
///
/// Implementations do their work outside the main actor, so every method may be called from it.
/// Methods throw `VaultError`. Only `importFile` and `export` can be cancelled: they then throw `CancellationError`. The other
/// methods ignore the cancellation of the calling task, so a change either happens or throws a `VaultError`.
/// Everything except `vaultExists`, `createVault`, the `unlock` methods, `biometricStatus`, `lock`, `cloudVault`, the
/// `joinVault` methods, `keepsEverythingOnDevice` and `syncStates` throws `VaultError.locked` while the vault is locked. A folder of `nil` is the top level of the vault.
public protocol VaultService: Sendable {
    // MARK: Setup and lock

    /// This one, `createVault` and both `unlock` methods throw `VaultError.inUse` while another instance of the app
    /// works with the vault.
    func vaultExists() async throws -> Bool
    /// Creates a vault and leaves it unlocked. The returned recovery key cannot be obtained again.
    func createVault(password: String) async throws -> RecoveryKeyCode
    func unlock(password: String) async throws
    /// Unlocks the vault and replaces the forgotten password. When this fails, the vault stays locked and
    /// the old password valid. The recovery key does not change. Works also without a connection; when another device
    /// changed the password meanwhile, that one counts and `SyncState.keyNotice` is `.refused`.
    func unlock(recoveryKey: RecoveryKeyCode, newPassword: String) async throws
    /// Wipes keys from memory. Open readers and a running import end with `VaultError.locked`. Closes a prompt for
    /// biometrics; its answer is dropped.
    func lock() async

    // MARK: iCloud

    /// Whether iCloud has a vault, asked once without waiting for the network. Ask before offering to create a vault, and
    /// offer `startSync` only when there is an account.
    func cloudVault() async throws -> CloudVaultState
    /// Makes the vault from iCloud available on this device and leaves it unlocked. Returns before the catalog arrives;
    /// `syncStates` tells how far it is. On any error nothing is stored on this device.
    ///
    /// Besides the errors of `createVault` and `unlock` throws `.noCloudAccount`, `.cloudUnavailable`,
    /// `.cloudVaultNotFound` and `.cloud`.
    func joinVault(password: String) async throws
    /// Also replaces the forgotten password, first in iCloud. After an error the new password may already be valid there.
    /// The recovery key does not change, so the same call can be repeated.
    func joinVault(recoveryKey: RecoveryKeyCode, newPassword: String) async throws
    /// Connects the unlocked vault with the account that is signed in now, for good. Returns before anything is sent.
    /// When the account already has another vault, nothing is sent and `syncStates` says so. Does nothing for a vault that
    /// is already synchronized.
    func startSync() async throws
    /// The decision about a vault in the state `SyncState.Pause.removedFromCloud`; does nothing in another one. With
    /// `uploadAgain` what is on this device is sent again and the other devices with the vault add what they have, without
    /// a question. Otherwise the vault is not synchronized any more. Nothing is removed from this device.
    func resolveRemovedVault(uploadAgain: Bool) async throws
    /// The decision to use the account that is signed in now, in the state `SyncState.Pause.otherAccount`; does nothing in
    /// another one. The vault leaves its account, where it stays, and is uploaded from this device again. Throws
    /// `.cloudVaultExists` when there already is a vault. Tell the user `incompleteFileCount` first.
    func useCurrentAccount() async throws
    /// The files whose content is neither in iCloud nor complete on this device, sorted by name and without the trash.
    func itemsWithMissingContent() async throws -> [CatalogEntry]
    /// The number of files that are not complete on this device, although iCloud or another device may have the rest.
    /// Without `itemsWithMissingContent` and the trash.
    func incompleteFileCount() async throws -> Int
    /// Whether the system has everything that waits to be uploaded and goes on with it without the app. Newer than
    /// `SyncState.isHandedOver`.
    func isUploadHandedOver() async -> Bool
    /// Whether files over `SyncState.largeFile` are uploaded only over Wi-Fi. On until it is turned off; remembered on this
    /// device. `nil` on a device without this setting.
    func largeFilesWaitForWiFi() async -> Bool?
    /// Applies also to uploads that already run.
    func setLargeFilesWaitForWiFi(_ wait: Bool) async
    /// These files do not wait for Wi-Fi, until their upload is finished.
    func uploadOverCellular(_ ids: [FileID]) async throws
    /// Synchronizes now and waits for it. A full storage of iCloud is tried again too. Does nothing for a vault that is
    /// not synchronized.
    func syncNow() async throws
    /// Whether the content of all files stays on this device. On until it is turned off; remembered on this device.
    func keepsEverythingOnDevice() async -> Bool
    /// Turned off, the content that is safely in iCloud follows `CacheLimit.mac`. After an error nothing changes.
    func setKeepsEverythingOnDevice(_ keeps: Bool) async throws
    /// Every use starts with the current state. A slow reader gets only the newest one.
    nonisolated var syncStates: AsyncStream<SyncState> { get }

    // MARK: Keys

    /// Replaces the password of the unlocked vault, which stays unlocked. The files are not encrypted again and the
    /// recovery key does not change. Returns only when the change is stored durably; on any error the old password
    /// stays valid. A wrong `current` is `.wrongPassword`.
    ///
    /// For a synchronized vault this and `replaceRecoveryKey` first save the change in iCloud. Without an answer from there
    /// they throw `.cloudUnavailable` or `.noCloudAccount`, and `.keysChangedElsewhere` when another device was first.
    /// When it is not certain that iCloud has the change, they succeed and `SyncState.keyNotice` is `.unconfirmed`.
    func changePassword(from current: String, to new: String) async throws
    /// Replaces the recovery key of the unlocked vault. Returns only when the change is stored durably; the old key
    /// then no longer works. On any error the old key stays valid. The returned key cannot be obtained again, so it
    /// is returned even when the vault was locked meanwhile.
    func replaceRecoveryKey(password: String) async throws -> RecoveryKeyCode
    /// Whether the stored recovery part is visibly damaged, so that no recovery key opens the vault, or the user may not
    /// have the last recovery key, because `confirmRecoveryKey` was not called.
    func needsNewRecoveryKey() async throws -> Bool
    /// To be called when the user has saved the key from `replaceRecoveryKey`. Works also after a lock.
    func confirmRecoveryKey() async throws

    // MARK: Biometrics

    /// Whether this device can open the vault with biometrics. Never shows a prompt.
    func biometricStatus() async throws -> BiometricStatus
    /// Keeps a copy of the key of the unlocked vault on this device, readable only after the user is recognized. The
    /// password is checked first; a wrong one is `.wrongPassword` and nothing is stored.
    func turnOnBiometrics(password: String) async throws
    /// Deletes the copy of the key.
    func turnOffBiometrics() async throws
    /// Shows a prompt with `reason` and unlocks the vault. Throws `.biometricKeyLost` when it cannot work any more; the
    /// status then stays lost until the vault is unlocked with the password or the recovery key.
    func unlockWithBiometrics(reason: String) async throws

    // MARK: Browsing

    func item(_ id: FileID) async throws -> CatalogEntry
    /// Sorted by name, without items in the trash.
    func children(of folder: FileID?) async throws -> [CatalogEntry]
    /// The folders above an item, from the top level down, without the item itself.
    func path(to id: FileID) async throws -> [CatalogEntry]
    func status(of id: FileID) async throws -> ItemStatus
    /// The files and folders the user can see. Only about these iCloud is asked how much of them other devices have
    /// uploaded. Does nothing while the vault is locked; a lock forgets them.
    func setShownItems(_ ids: Set<FileID>) async
    /// Whether the vault belongs to an iCloud account. Without it nothing can be downloaded or removed from this device.
    func isSynchronized() async throws -> Bool
    /// How the content of the item is kept on this device. For a folder also of everything in it, also when the folder
    /// already has the mode: the items lose their own modes and can get another one afterwards. Never refused: content that is not safely in iCloud stays until it is.
    func setMode(_ mode: StorageMode, of id: FileID) async throws
    /// Removes the content of an automatic item from this device once and does not change its mode. An open file goes when
    /// it is closed. What is always offline stays, and so does everything when the settings keep it.
    ///
    /// Returns how many files in a folder stay until they are uploaded; each is then removed by itself. For a single file
    /// that is not safely in iCloud it throws `.notInCloudYet` or `.cloudNotChecked`, unless nothing of it is on this
    /// device.
    func removeFromDevice(_ id: FileID) async throws -> Int
    func usage() async throws -> StorageUsage
    /// A small picture of a file, or the picture chosen for a folder, as JPEG, at most 512 pixels wide and high, decrypted
    /// only into memory. Also when the content is not on this device or the item is in the trash. `nil` when there is none
    /// or it is damaged.
    func thumbnail(of id: FileID) async throws -> Data?
    /// Those of the folders that have a chosen picture on this device.
    func foldersWithPicture(among ids: [FileID]) async throws -> Set<FileID>

    // MARK: Changes

    /// Replaces the thumbnail of a video on all devices by one made from `frame`, a picture that is upright. What is not a
    /// video or is in the trash is `.itemNotFound`.
    func setThumbnail(_ frame: CGImage, of id: FileID) async throws
    /// Gives a folder a picture made from `image`, which is upright, on all devices; `nil` removes it. What is not a folder
    /// or is in the trash is `.itemNotFound`.
    func setPicture(_ image: CGImage?, ofFolder id: FileID) async throws
    func createFolder(named name: String, in parent: FileID?) async throws -> CatalogEntry
    /// Allows a name that a sibling already has.
    func rename(_ id: FileID, to name: String) async throws -> CatalogEntry
    func move(_ id: FileID, into parent: FileID?) async throws -> CatalogEntry
    /// Returns only when the file is stored durably, so the original may be deleted afterwards.
    /// On any error nothing is left in the vault. A name already used in the folder gets a number.
    /// `name` replaces the name of `source`; its extension decides the type.
    ///
    /// The caller holds the access to a security-scoped `source` for the whole call.
    /// A `source` that is only in the cloud is downloaded first by the service it belongs to.
    /// `progress` is called on any thread. It gets `.encrypting(0)` once the file is on the device; a successful import
    /// stored the file exactly as it is during this call.
    func importFile(
        at source: URL, named name: String?, into parent: FileID?, progress: @escaping @Sendable (ImportStep) -> Void
    ) async throws -> CatalogEntry
    /// Takes files that the share extension has left for this vault into its top level. It happens by itself after each
    /// unlock; call it also when the app becomes active with the vault open. Waits for one that already runs. When it
    /// adds something, `SyncState.catalogVersion` grows.
    ///
    /// Returns one problem for each file that stays where it was; the next call tries it again.
    func takeOverSharedFiles() async throws -> [SharedFileProblem]
    /// Writes the readable content of one file to `target`, which it replaces. A folder is `.itemNotFound`. An existing
    /// `target` keeps its attributes except the dates: they are the original date of the file, when it is known and can be
    /// stored there. After an error or a cancellation no unfinished file stays there.
    /// `progress` is called on any thread.
    func export(_ id: FileID, to target: URL, progress: @escaping @Sendable (ExportStep) -> Void) async throws

    // MARK: Trash

    func moveToTrash(_ id: FileID) async throws
    /// Items moved to the trash, newest first. The content of a trashed folder is not listed separately.
    func trash() async throws -> [CatalogEntry]
    /// Returns the item to its folder, or to the top level when the folder is in the trash or gone.
    func restore(_ id: FileID) async throws -> CatalogEntry
    /// Only for an item listed in `trash()`; anything else is `.itemNotFound`. A folder is `.catalogIncomplete` until a
    /// joined vault has its whole catalog.
    func deletePermanently(_ id: FileID) async throws
    /// Everything in the trash now, for emptying it.
    func trashContents() async throws -> TrashContents
    /// Deletes those of `contents.items` that are still in the trash, either all of them or none. What was restored or came
    /// to the trash later stays and is no error; what came into a deleted folder later moves to the top level.
    func deletePermanently(_ ids: [FileID], of contents: TrashContents) async throws

    // MARK: Content

    /// Opens a file for reading. A folder is `.itemNotFound`.
    func openContent(_ id: FileID) async throws -> any ContentReader
}

/// Why a file from the share extension is not in the vault yet.
public enum SharedFileProblem: Error, Equatable, Sendable {
    /// Saved by a newer version of the app.
    case newerVersion
    case damaged
    case failed(VaultError)
}

/// What an import of a file is doing.
public enum ImportStep: Sendable, Equatable {
    /// The file is only in the cloud and is being downloaded. The finished part is from 0 to 1, `nil` if not known.
    case downloading(Double?)
    /// The finished part from 0 to 1, never falling.
    case encrypting(Double)
}

extension VaultService {
    public func isUploadHandedOver() async -> Bool { false }
    public func largeFilesWaitForWiFi() async -> Bool? { nil }
    public func setLargeFilesWaitForWiFi(_ wait: Bool) async {}
    public func uploadOverCellular(_ ids: [FileID]) async throws {}

    public func setShownItems(_ ids: Set<FileID>) async {}

    public func importFile(
        at source: URL, into parent: FileID?, progress: @escaping @Sendable (ImportStep) -> Void
    ) async throws -> CatalogEntry {
        try await importFile(at: source, named: nil, into: parent, progress: progress)
    }

    public func export(_ id: FileID, to target: URL) async throws { try await export(id, to: target) { _ in } }
}

/// What an export of a file is doing, with the finished part from 0 to 1.
public enum ExportStep: Sendable, Equatable {
    /// The content is not whole on this device and is being downloaded.
    case downloading(Double)
    case writing(Double)

    /// Whether the file really moved forward: more of it is downloaded or written than before.
    func isAhead(of earlier: ExportStep) -> Bool {
        switch (earlier, self) {
        case (.downloading(let earlier), .downloading(let part)), (.writing(let earlier), .writing(let part)):
            part > earlier
        case (.downloading, .writing): true
        case (.writing(let earlier), .downloading(let part)):
            // A download comes only before the writing.
            earlier == 0 && part > 0
        }
    }
}

/// Random access to the content of one file, decrypted only into memory. Release it when the viewer closes.
public protocol ContentReader: Sendable {
    var entry: CatalogEntry { get }
    /// `range` must lie within `0..<length`; otherwise `VaultError.invalidRange`.
    /// Throws `VaultError.locked` once the vault is locked and `.contentDamaged` for a damaged chunk.
    /// Content that is only in iCloud is downloaded first; without a connection it is `.notAvailableOffline`.
    func read(_ range: Range<Int64>) async throws -> Data
}

extension ContentReader {
    /// The size of the content in bytes.
    public var length: Int64 { entry.layout?.plaintextLength ?? 0 }
}

/// Where the content of an item is. A folder has the first of the states up to `downloading` that applies to any file in
/// it, otherwise one by the sum of its files. Files in the trash do not count.
public enum ItemState: Sendable, Equatable {
    /// The content is neither in iCloud nor complete on this device: a damage the user must see.
    case missing
    /// At most 99 until iCloud confirms the content.
    case uploading(percent: Int)
    case waitingForUpload
    /// There is only cellular data, and the file is too large for it.
    case waitingForWiFi
    /// Everything is sent, only the last confirmation of iCloud is missing.
    case finishing
    /// The vault does not synchronize.
    case onlyOnThisDevice
    /// Another device has yet to upload it.
    case notUploadedYet
    /// The same, but iCloud already has a part, from 1 to 99 percent.
    case uploadingElsewhere(percent: Int)
    case downloading(percent: Int)
    /// These three are also safely in iCloud.
    case onDevice
    /// The share by size, from 1 to 99.
    case partial(percent: Int)
    case inCloudOnly
}

/// How the content of an item is kept on this device. Every device has its own modes.
public enum StorageMode: Sendable, CaseIterable {
    /// What has been downloaded stays while there is room.
    case automatic
    case alwaysOffline
    /// Here only while it is open or not safely in iCloud yet.
    case alwaysOnline
}

/// Where the mode of an item comes from.
public enum ModeSource: Sendable, Equatable {
    /// Nobody has set any, so it is automatic.
    case device
    case own
    /// The nearest folder above it with a mode.
    case folder(FileID)
}

public struct ItemStatus: Sendable, Equatable {
    public let state: ItemState
    public let mode: StorageMode
    public let source: ModeSource
    /// The item is automatic and the settings keep everything that is.
    public let isKeptBySettings: Bool
    /// Content is moving right now, in the direction `state` tells. A transfer that waits or stands does not move.
    public let isMoving: Bool
    /// The content is downloaded by itself and stays.
    public var isKept: Bool { mode == .alwaysOffline || isKeptBySettings }

    public init(
        state: ItemState, mode: StorageMode = .automatic, source: ModeSource = .device, isKeptBySettings: Bool = false,
        isMoving: Bool = false
    ) {
        self.state = state
        self.mode = mode
        self.source = source
        self.isKeptBySettings = isKeptBySettings
        self.isMoving = isMoving
    }
}

public struct StorageUsage: Sendable, Equatable {
    /// The size of all files in the vault, including the trash.
    public let vaultBytes: Int64
    /// How much of it is stored on this device.
    public let localBytes: Int64

    public init(vaultBytes: Int64, localBytes: Int64) {
        self.vaultBytes = vaultBytes
        self.localBytes = localBytes
    }
}
