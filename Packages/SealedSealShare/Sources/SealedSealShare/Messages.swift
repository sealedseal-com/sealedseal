import Foundation
import SealedSealStorage

/// Why a file was not saved. It never carries a name or a path.
public enum FileProblem: Equatable, Sendable, CaseIterable {
    case notAFile, unreadable, changed, notDownloaded, diskFull, other

    init(_ error: any Error) {
        self =
            switch error as? StorageError {
            case .notARegularFile: .notAFile
            case .sourceUnreadable, .invalidName: .unreadable
            case .sourceChanged: .changed
            case .sourceDownloadFailed: .notDownloaded
            case .diskFull: .diskFull
            default: .other
            }
    }

    var message: LocalizedStringResource {
        switch self {
        case .notAFile: .notShared
        case .unreadable: .share("The file could not be read.")
        case .changed: .share("The file changed while it was being saved.")
        case .notDownloaded: .share("The file could not be downloaded.")
        case .diskFull: .share("There is not enough free space on this device.")
        case .other: .share("The file could not be saved.")
        }
    }
}

extension ShareModel.StopReason {
    var message: LocalizedStringResource {
        switch self {
        case .captured:
            .share("Files cannot be saved while the screen is recorded or mirrored, or the audio goes to AirPlay.")
        case .noVault: .share("Open SealedSeal and unlock the vault first. Then share the files again.")
        case .biometricsOff:
            .share("Turn on Face ID or Touch ID in the settings of SealedSeal. Then share the files again.")
        case .noFile: .notShared
        case .promptCancelled: .share("Nothing was saved, because Face ID or Touch ID was cancelled.")
        case .notRecognized: .share("You were not recognized. Nothing was saved.")
        case .keyUnavailable:
            .share("The vault cannot be used now. Open SealedSeal and unlock it, then share the files again.")
        case .cancelled: .share("Saving was cancelled.")
        case .expired: .share("The system stopped the saving. Share the remaining files again.")
        }
    }
}

extension LocalizedStringResource {
    /// For a text or a link, and also for a folder: the files that wait for the app have no place for a structure.
    fileprivate static var notShared: LocalizedStringResource {
        .share(
            "This app did not share the files themselves. In SealedSeal choose Import and pick the files or the folder there."
        )
    }

    static func share(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, table: "Share", bundle: .module)
    }
}
