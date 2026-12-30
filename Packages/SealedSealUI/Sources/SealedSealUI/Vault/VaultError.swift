import Foundation
import SealedSealCore

/// Why the vault refused or failed to do something. It never carries names, paths or content.
public enum VaultError: Error, Equatable, Sendable {
    case vaultNotFound, vaultAlreadyExists
    /// Another running instance of the app works with the vault.
    case inUse
    case wrongPassword, wrongRecoveryKey
    /// The data needed to unlock the vault is damaged.
    case vaultDamaged
    /// The vault was written by a newer version of the app.
    case newerVersion
    case locked
    /// The screen or audio is shared, so the vault does not open.
    case sharing
    /// Biometrics are off, or this device cannot use them now.
    case biometricsUnavailable
    case biometricsCancelled, biometricsNotRecognized
    case biometricKeyLost(BiometricLoss)
    case diskFull
    case unsupportedType, notARegularFile, sourceUnreadable, sourceChanged
    /// The file is only in the cloud and could not be downloaded.
    case sourceDownloadFailed
    /// The time the system gives the app in the background ran out.
    case importInterrupted
    case itemNotFound, notAFolder, invalidName, wouldCreateCycle
    /// Not everything in the folder may have arrived from iCloud yet, so it cannot be deleted permanently.
    case catalogIncomplete
    case contentNotLocal
    /// The content is only in iCloud and there is no connection.
    case notAvailableOffline
    /// This many files cannot be removed from this device, because they are not safely in iCloud.
    case notInCloudYet(files: Int)
    /// Whether the file is still in iCloud has yet to be checked.
    case cloudNotChecked
    /// This folder keeps the item on this device.
    case pinnedByFolder(FileID)
    case contentDamaged(chunk: Int)
    case invalidRange
    case exportFailed
    case noCloudAccount
    /// There is no answer from iCloud.
    case cloudUnavailable
    case cloudVaultNotFound
    case cloudVaultExists
    /// Any other failure of iCloud, with its code for a bug report.
    case cloud(code: Int)
    /// Another device changed the password or the recovery key, and this one has not been unlocked with it yet.
    case keysChangedElsewhere
    /// Any other failure of the storage, with its code for a bug report.
    case storage(code: Int32)

    /// What happened and what the user can do about it.
    public var message: LocalizedStringResource {
        switch self {
        case .vaultNotFound: .error("There is no vault on this device.")
        case .vaultAlreadyExists: .error("There already is a vault on this device.")
        case .inUse: .error("The vault is already open in another copy of SealedSeal. Quit it and try again.")
        case .wrongPassword: .error("The password is not correct.")
        case .wrongRecoveryKey: .error("This recovery key does not open the vault.")
        case .vaultDamaged: .error("The data needed to unlock the vault is damaged.")
        case .newerVersion: .error("The vault was created by a newer version of SealedSeal. Update the app.")
        case .locked: .error("The vault is locked.")
        case .sharing:
            .error("The vault does not open while the screen or audio is shared. Stop sharing and try again.")
        case .biometricsUnavailable:
            .error("Touch ID or Face ID cannot be used now. Use the password.")
        case .biometricsCancelled: .error("Unlocking with Touch ID or Face ID was cancelled.")
        case .biometricsNotRecognized: .error("You were not recognized. Try again or use the password.")
        case .biometricKeyLost(.enrollmentChanged):
            .error("The fingerprints or the face on this device have changed. Unlock with the password.")
        case .biometricKeyLost(.passcodeRemoved):
            .error("The passcode of this device was removed. Unlock with the password.")
        case .biometricKeyLost(.keyMissing):
            .error("The key for Touch ID or Face ID is no longer on this device. Unlock with the password.")
        case .diskFull: .error("There is not enough free space on this device. Free some space and try again.")
        case .unsupportedType:
            .error("This file type is not supported. You can import JPG, HEIC, MP4, MOV, PDF and TXT files.")
        case .notARegularFile: .error("Only files can be imported, not folders.")
        case .sourceUnreadable: .error("The file could not be read.")
        case .sourceDownloadFailed:
            .error(
                """
                The file could not be downloaded from the cloud. Check that the app of the service is running and signed in, \
                and that you are connected.
                """
            )
        case .sourceChanged: .error("The file changed while it was being imported. Try again.")
        case .importInterrupted:
            .error("The import stopped because the app was in the background for too long. Import the file again.")
        case .itemNotFound: .error("The item is no longer in the vault.")
        case .notAFolder: .error("Items can only be moved into a folder.")
        case .invalidName: .error("This name cannot be used. It must not be empty, too long or contain a slash.")
        case .wouldCreateCycle: .error("A folder cannot be moved into itself.")
        case .catalogIncomplete:
            .error(
                "Not everything has arrived from iCloud yet. The folder can be deleted permanently when the vault is loaded."
            )
        case .contentNotLocal: .error("The content of the file is not on this device.")
        case .notAvailableOffline:
            .error("The file is only in iCloud and this device is offline. Connect to the internet and try again.")
        case .notInCloudYet:
            .error("The file is not in iCloud yet. It stays on this device until it is uploaded.")
        case .cloudNotChecked:
            .error("It is being checked that the file is still in iCloud. Try again in a moment.")
        case .pinnedByFolder: .error("The item is kept on this device by a folder it is in.")
        case .contentDamaged: .error("The content of the file is damaged.")
        case .invalidRange: .error("The file could not be read.")
        case .exportFailed: .error("The file could not be exported.")
        case .noCloudAccount: .error("Sign in to iCloud in the system settings and try again.")
        case .cloudUnavailable: .error("iCloud is not available now. Check your connection and try again.")
        case .cloudVaultNotFound: .error("There is no vault in iCloud.")
        case .cloudVaultExists: .error("There already is another vault in iCloud.")
        case .cloud(let code): .error("Could not synchronize (code \(code)).")
        case .keysChangedElsewhere:
            .error("The password or the recovery key was changed on another device. Use the password set there.")
        case .storage(let code): .error("The storage of the vault reported an error (code \(code)).")
        }
    }
}

extension LocalizedStringResource {
    fileprivate static func error(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, table: "Errors", bundle: .module)
    }
}
