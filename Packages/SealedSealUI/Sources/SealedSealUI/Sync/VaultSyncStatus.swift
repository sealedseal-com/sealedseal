import Foundation

/// The one thing to say about the sync of the whole vault: what stops it first, then what it is doing.
enum VaultSyncStatus: Equatable {
    case synchronized, synchronizing
    /// This device was away, so other devices may have changes it does not show yet.
    case catchingUp
    /// Nothing is known to wait, but iCloud was not asked for a while.
    case lastChecked(Date)
    case unreadable(Int), withoutFolder(Int)
    case uploading(bytes: Int64, wasInterrupted: Bool = false)
    case waitingChanges(Int)
    /// Only large files are left, and there is only cellular data.
    case waitingForWiFi(bytes: Int64)
    case loadingCatalog(items: Int)
    case busy(until: Date? = nil)
    case offline, stalled, storageFull, deviceFull, signedOut, otherAccount, otherVault, removedFromCloud
    case failed(VaultError)

    /// `nil` for a vault that is not synchronized. `isCurrent` tells that iCloud had nothing new a short while ago.
    init?(_ state: SyncState, isCurrent: Bool) {
        guard state.phase != .off else { return nil }
        if let pause = state.pause {
            self = Self.paused(pause, until: state.retryAt)
        } else if let failure = state.failure {
            self = .failed(failure)
        } else if let items = state.loadedItems {
            self = .loadingCatalog(items: items)
        } else if !isCurrent, state.phase != .idle {
            self = .catchingUp
        } else if state.waitingChanges > 0 {
            // The other devices show something else until they are sent, unlike with content.
            self = .waitingChanges(state.waitingChanges)
        } else if state.waitingBytes > state.wifiBytes {
            // Without what cannot be sent now.
            self = .uploading(bytes: state.waitingBytes - state.wifiBytes, wasInterrupted: state.wasInterrupted)
        } else if state.wifiBytes > 0 {
            self = .waitingForWiFi(bytes: state.wifiBytes)
        } else {
            self = Self.withNothingToSend(state, isCurrent: isCurrent)
        }
    }

    private static func withNothingToSend(_ state: SyncState, isCurrent: Bool) -> Self {
        if state.unreadableItems > 0 { return .unreadable(state.unreadableItems) }
        if state.itemsWithoutFolder > 0 { return .withoutFolder(state.itemsWithoutFolder) }
        guard state.phase == .idle, !state.hasFilesToFinish else { return .synchronizing }
        if isCurrent { return .synchronized }
        return state.checkedAt.map { .lastChecked($0) } ?? .catchingUp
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
        case .catchingUp: .sync("Checking for changes…")
        case .lastChecked(let date): .sync("Last checked \(date, format: .checkTime)")
        case .unreadable(let count): .sync("\(count) items cannot be read")
        case .withoutFolder(let count): .sync("\(count) items waiting for their folder")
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
        case .catchingUp:
            .sync("Checking iCloud for changes from your other devices. Until then, something may be missing here.")
        case .lastChecked(let date):
            .sync(
                "iCloud was last checked \(date, format: .checkTime). Newer changes from your other devices may not be here yet."
            )
        case .unreadable(let count):
            .sync(
                "\(count) items from iCloud cannot be read here. They may need a newer version of the app. They stay in iCloud unchanged."
            )
        case .withoutFolder(let count):
            .sync(
                "\(count) items are not shown yet, because their folder has not arrived from another device. They will appear in it."
            )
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
        case .synchronizing, .loadingCatalog, .catchingUp, .withoutFolder: "arrow.triangle.2.circlepath.icloud"
        case .lastChecked: "icloud"
        case .uploading, .waitingChanges: "icloud.and.arrow.up"
        case .waitingForWiFi: "wifi"
        case .offline, .signedOut: "icloud.slash"
        case .otherVault: "internaldrive"
        case .stalled, .busy, .storageFull, .deviceFull, .otherAccount, .removedFromCloud, .failed, .unreadable:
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
    /// Also with the day, because it may have been yesterday.
    fileprivate static var checkTime: Self { .dateTime.day().month().hour().minute() }
}
