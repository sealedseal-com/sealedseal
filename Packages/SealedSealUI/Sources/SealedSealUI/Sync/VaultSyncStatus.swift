import Foundation

/// The one thing to say about the sync of the whole vault: what stops it first, then what it is doing.
enum VaultSyncStatus: Equatable {
    case synchronized, synchronizing
    case uploading(bytes: Int64)
    case waitingChanges(Int)
    case loadingCatalog(items: Int)
    case offline, busy, storageFull, deviceFull, signedOut, otherAccount, otherVault, removedFromCloud
    case failed(VaultError)

    /// `nil` for a vault that is not synchronized.
    init?(_ state: SyncState) {
        guard state.phase != .off else { return nil }
        if let pause = state.pause {
            self = Self.paused(pause)
        } else if let failure = state.failure {
            self = .failed(failure)
        } else if let items = state.loadedItems {
            self = .loadingCatalog(items: items)
        } else if state.waitingBytes > 0 {
            self = .uploading(bytes: state.waitingBytes)
        } else if state.waitingChanges > 0 {
            self = .waitingChanges(state.waitingChanges)
        } else {
            self = state.phase == .idle ? .synchronized : .synchronizing
        }
    }

    private static func paused(_ pause: SyncState.Pause) -> Self {
        switch pause {
        case .offline: .offline
        case .busy: .busy
        case .storageFull: .storageFull
        case .deviceFull: .deviceFull
        case .noAccount: .signedOut
        case .otherAccount: .otherAccount
        case .otherVault: .otherVault
        case .removedFromCloud: .removedFromCloud
        }
    }

    /// Whether to offer Try Again. Everything else goes on by itself or needs something else first.
    var canTryAgain: Bool {
        switch self {
        case .storageFull, .deviceFull, .failed: true
        default: false
        }
    }

    /// Whether nothing is sent until the user decides in the settings, or signs in to the original account.
    var needsDecision: Bool { self == .removedFromCloud || self == .otherAccount }

    /// For the status bar.
    var title: LocalizedStringResource {
        switch self {
        case .synchronized: .sync("Synchronized")
        case .synchronizing: .sync("Synchronizing…")
        case .uploading(let bytes): .sync("Uploading · \(bytes, format: .vaultSize) left")
        case .waitingChanges(let count): .sync("\(count) changes waiting to be sent")
        case .loadingCatalog(let items): .sync("Loading the catalog… \(items) items")
        case .offline: .sync("Waiting for a connection")
        case .busy: .sync("iCloud is busy")
        case .storageFull: .sync("iCloud storage is full")
        case .deviceFull: .sync("Not enough space on this device")
        case .signedOut: .sync("iCloud is not available")
        case .otherAccount: .sync("Another Apple Account")
        case .otherVault: .sync("Only on this device")
        case .removedFromCloud: .sync("Removed from iCloud")
        case .failed: .sync("Could not synchronize")
        }
    }

    /// The whole message, for the settings and VoiceOver. `nil` when the title says everything.
    var explanation: LocalizedStringResource? {
        switch self {
        case .synchronized, .synchronizing, .uploading, .waitingChanges, .loadingCatalog, .busy: nil
        case .offline: .sync("Offline. Changes will be sent later.")
        case .storageFull:
            .sync(
                "iCloud storage is full. Uploading is paused, nothing is lost. Free some space or get more storage in the iCloud settings."
            )
        case .deviceFull:
            .sync(
                "There is not enough free space on this device. Downloading is paused. Free some space and try again.")
        case .signedOut:
            .sync(
                "iCloud is not available. The vault stays on this device. Sign in to iCloud to continue synchronizing.")
        case .otherAccount:
            .sync("This vault belongs to another Apple Account. Sign in to that account to continue synchronizing.")
        case .otherVault: .sync("There already is another vault in iCloud. This one stays only on this device.")
        case .removedFromCloud:
            .sync("The vault was removed from iCloud. What is on this device is still here.")
        case .failed(let error): error.message
        }
    }

    var icon: String {
        switch self {
        case .synchronized: "checkmark.icloud"
        case .synchronizing, .loadingCatalog: "arrow.triangle.2.circlepath.icloud"
        case .uploading, .waitingChanges: "icloud.and.arrow.up"
        case .offline, .signedOut: "icloud.slash"
        case .otherVault: "internaldrive"
        case .busy, .storageFull, .deviceFull, .otherAccount, .removedFromCloud, .failed: "exclamationmark.icloud"
        }
    }
}

extension SyncState.KeyNotice {
    /// `nil` when the user has nothing to do or to keep because of a change made on this device.
    var message: LocalizedStringResource? {
        switch self {
        case .unconfirmed:
            .sync(
                "iCloud has not confirmed the change. Keep the old password and recovery key until you are online and this message is gone."
            )
        case .refused:
            .sync(
                "Another device made a change earlier, so the new password or recovery key from here is not valid. Use those from there."
            )
        case .changedElsewhere, .damagedInCloud, .newerVersion: nil
        }
    }
}
