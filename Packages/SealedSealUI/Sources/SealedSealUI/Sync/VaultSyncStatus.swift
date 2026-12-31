import Foundation

/// The one thing to say about the sync of the whole vault: what stops it first, then what it is doing.
enum VaultSyncStatus: Equatable {
    case synchronized, synchronizing
    case uploading(bytes: Int64, wasInterrupted: Bool = false)
    case waitingChanges(Int)
    /// Only large files are left, and there is only cellular data.
    case waitingForWiFi(bytes: Int64)
    case loadingCatalog(items: Int)
    case busy(until: Date? = nil)
    case offline, stalled, storageFull, deviceFull, signedOut, otherAccount, otherVault, removedFromCloud
    case failed(VaultError)

    /// `nil` for a vault that is not synchronized.
    init?(_ state: SyncState) {
        guard state.phase != .off else { return nil }
        if let pause = state.pause {
            self = Self.paused(pause, until: state.retryAt)
        } else if let failure = state.failure {
            self = .failed(failure)
        } else if let items = state.loadedItems {
            self = .loadingCatalog(items: items)
        } else if state.waitingBytes > state.wifiBytes {
            // Without what cannot be sent now.
            self = .uploading(bytes: state.waitingBytes - state.wifiBytes, wasInterrupted: state.wasInterrupted)
        } else if state.waitingChanges > 0 {
            self = .waitingChanges(state.waitingChanges)
        } else if state.wifiBytes > 0 {
            self = .waitingForWiFi(bytes: state.wifiBytes)
        } else {
            self = state.phase == .idle ? .synchronized : .synchronizing
        }
    }

    private static func paused(_ pause: SyncState.Pause, until date: Date?) -> Self {
        switch pause {
        case .offline: .offline
        case .stalled: .stalled
        case .busy: .busy(until: date)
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
        case .uploading(let bytes, _): .sync("Uploading · \(bytes, format: .vaultSize) left")
        case .waitingChanges(let count): .sync("\(count) changes waiting to be sent")
        case .waitingForWiFi(let bytes): .sync("Waiting for Wi-Fi · \(bytes, format: .vaultSize)")
        case .loadingCatalog(let items): .sync("Loading the catalog… \(items) items")
        case .offline: .sync("Waiting for a connection")
        case .stalled: .sync("Nothing is moving, trying again")
        case .busy(nil): .sync("iCloud is busy")
        case .busy(let date?): .sync("iCloud is busy until \(date, format: .timeOfDay)")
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
        case .synchronized, .synchronizing, .uploading(_, false), .waitingChanges, .loadingCatalog: nil
        case .uploading(let bytes, true):
            .sync(
                "The system interrupted the upload in the background. It goes on now, \(bytes, format: .vaultSize) left."
            )
        case .waitingForWiFi(let bytes):
            .sync("Large files wait for Wi-Fi, \(bytes, format: .vaultSize). Everything else is uploaded.")
        case .stalled:
            .sync("Transfers have not moved for a while. The app repeats them by itself, nothing is lost.")
        case .busy(nil): .sync("iCloud asks the app to wait. It goes on by itself, nothing is lost.")
        case .busy(let date?):
            .sync(
                "iCloud asks the app to wait until \(date, format: .timeOfDay). It goes on by itself, nothing is lost."
            )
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
        case .waitingForWiFi: "wifi"
        case .offline, .signedOut: "icloud.slash"
        case .otherVault: "internaldrive"
        case .stalled, .busy, .storageFull, .deviceFull, .otherAccount, .removedFromCloud, .failed:
            "exclamationmark.icloud"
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

extension FormatStyle where Self == Date.FormatStyle {
    /// Hours and minutes.
    fileprivate static var timeOfDay: Self { .dateTime.hour().minute() }
}
