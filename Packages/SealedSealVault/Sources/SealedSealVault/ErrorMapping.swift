import Foundation
import SealedSealCore
import SealedSealStorage
import SealedSealSync
import SealedSealUI

/// Runs the work and turns the errors of the lower packages into `VaultError`. A cancelled work stays cancelled.
func mappingErrors<T>(_ body: () throws -> T) throws -> T {
    do { return try body() } catch { throw VaultError(mapping: error) }
}

func mappingErrors<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
    do { return try await body() } catch let error as CancellationError { throw error } catch {
        throw VaultError(mapping: error)
    }
}

extension VaultError {
    init(errno code: Int32) {
        self = code == ENOSPC || code == EDQUOT ? .diskFull : .storage(code: code)
    }

    /// An unexpected error keeps nothing of its description, which could contain a name or a path.
    init(mapping error: any Error) {
        self =
            switch error {
            case let error as VaultError: error
            case let error as StorageError: Self.mapped(error)
            case let error as CoreError: Self.mapped(error)
            case let error as CloudError: Self.mapped(error)
            default: .storage(code: -1)
            }
    }

    // swiftlint:disable:next cyclomatic_complexity
    private static func mapped(_ error: StorageError) -> VaultError {
        switch error {
        case .vaultNotFound: .vaultNotFound
        case .vaultAlreadyExists: .vaultAlreadyExists
        // The key came from the header of this vault, so the header and the catalog do not belong together.
        case .wrongVaultKey: .vaultDamaged
        case .closed: .locked
        case .newerDatabase: .newerVersion
        case .database(let code): .storage(code: code)
        case .io(let code): .init(errno: code)
        case .diskFull: .diskFull
        case .notARegularFile: .notARegularFile
        case .sourceUnreadable: .sourceUnreadable
        case .sourceDownloadFailed: .sourceDownloadFailed
        case .sourceChanged: .sourceChanged
        case .itemNotFound: .itemNotFound
        case .notAFolder: .notAFolder
        case .invalidName: .invalidName
        case .wouldCreateCycle: .wouldCreateCycle
        case .catalogIncomplete: .catalogIncomplete
        case .contentNotLocal: .contentNotLocal
        case .contentDamaged(let chunk): .contentDamaged(chunk: chunk)
        case .notInCloudYet(let files): .notInCloudYet(files: files)
        case .cloudNotChecked: .cloudNotChecked
        // Only the sync confirms chunks, and the service knows a header in iCloud.
        case .chunksNotConfirmed, .headerIsSynchronized: .storage(code: -1)
        }
    }

    private static func mapped(_ error: CloudError) -> VaultError {
        switch error {
        case .offline, .stalled, .throttled, .accountUnavailable: .cloudUnavailable
        case .notSignedIn: .noCloudAccount
        default: .cloud(code: error.code)
        }
    }

    private static func mapped(_ error: CoreError) -> VaultError {
        switch error {
        case .wrongPassword: .wrongPassword
        case .unsupportedVersion: .newerVersion
        case .corruptedHeader, .authenticationFailed: .vaultDamaged
        // Argon2id did not get enough memory.
        case .kdfFailed: .storage(code: ENOMEM)
        case .invalidKeyLength, .invalidFileID, .malformed: .storage(code: -1)
        }
    }
}

extension SealedSealUI.ItemStatus {
    init(_ status: SealedSealStorage.ItemStatus) {
        let mode: SealedSealUI.StorageMode =
            switch status.mode {
            case .automatic: .automatic
            case .alwaysOffline: .alwaysOffline
            case .alwaysOnline: .alwaysOnline
            }
        let source: SealedSealUI.ModeSource =
            switch status.source {
            case .device: .device
            case .own: .own
            case .folder(let folder): .folder(folder)
            }
        self.init(
            state: SealedSealUI.ItemState(status.state), mode: mode, source: source,
            isKeptBySettings: status.isKept && status.mode == .automatic,
            isMoving: status.isMoving)
    }
}

extension SealedSealUI.ItemState {
    fileprivate init(_ state: SealedSealStorage.ItemState) {
        self =
            switch state {
            case .missing: .missing
            case .uploading(let percent): .uploading(percent: percent)
            case .waitingForUpload: .waitingForUpload
            case .waitingForWiFi: .waitingForWiFi
            case .finishing: .finishing
            case .onlyOnThisDevice: .onlyOnThisDevice
            case .notUploadedYet: .notUploadedYet
            case .uploadingElsewhere(let percent): .uploadingElsewhere(percent: percent)
            case .downloading(let percent): .downloading(percent: percent)
            case .onDevice: .onDevice
            case .partial(let percent): .partial(percent: percent)
            case .inCloudOnly: .inCloudOnly
            }
    }
}
