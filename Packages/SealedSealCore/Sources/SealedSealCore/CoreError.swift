/// Errors of the crypto core. They never carry readable data or keys.
public enum CoreError: Error, Equatable {
    case invalidKeyLength
    case invalidFileID
    /// The data was changed, moved to another position or file, cut off, or encrypted with another key.
    case authenticationFailed
    /// The data was written by a newer version of the format.
    case unsupportedVersion(UInt8)
    case wrongPassword
    case corruptedHeader
    case kdfFailed
    /// The input does not have the expected shape: wrong length, index, range or chunk size.
    case malformed
}
