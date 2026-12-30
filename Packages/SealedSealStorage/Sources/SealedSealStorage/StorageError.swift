import SealedSealCore

/// Errors of the local storage. They carry only codes, sizes, indexes and random identifiers, never readable data.
public enum StorageError: Error, Equatable {
    case vaultNotFound
    case vaultAlreadyExists
    case wrongVaultKey
    /// The header is in iCloud, so it cannot be changed only on this device.
    case headerIsSynchronized
    /// The vault was closed; its data can no longer be read or changed.
    case closed
    /// The database was written by a newer version of the app.
    case newerDatabase(version: Int)
    /// A failure of SQLite with its extended result code.
    case database(code: Int32)
    case io(errno: Int32)
    case diskFull

    case unsupportedType
    case notARegularFile
    case sourceUnreadable
    /// The source is only in the cloud and could not be downloaded.
    case sourceDownloadFailed
    /// The source file changed while it was being imported.
    case sourceChanged

    case itemNotFound
    case notAFolder
    case invalidName
    case wouldCreateCycle
    /// The vault was joined and not everything in this folder may be known yet, so it cannot be deleted permanently.
    case catalogIncomplete

    /// The chunks with these indexes are not on this device.
    case contentNotLocal(chunks: [Int])
    case contentDamaged(chunk: Int)
    /// iCloud has not confirmed all chunks of the file, so the content does not count as uploaded.
    case chunksNotConfirmed
    /// This many files are not safely in iCloud, so their content stays on this device.
    case notInCloudYet(files: Int)
    /// The file was confirmed by iCloud, but it has yet to be checked that this still holds.
    case cloudNotChecked
    /// The item is kept on the device by this pinned folder.
    case pinnedByFolder(FileID)
}
