import Foundation
import SealedSealStorage

/// The private database of the user in iCloud, as storage for sealed records.
///
/// Implementations throw `CloudError`, or `CancellationError` when the task was cancelled, and then they must end soon,
/// because the sync waits for them. An error does not mean that
/// the server did nothing: the response may have been lost after it stored the data.
public protocol CloudDatabase: Sendable {
    /// Identifies the account of the user. Never logged.
    func accountID() async throws -> String

    /// The random identifiers of the zones, without zones that do not exist.
    func zoneIDs() async throws -> [CloudZone: Data]

    /// Only for a new vault or after a decision of the user. A zone that exists stays as it is.
    func createZones(_ zones: Set<CloudZone>) async throws

    /// Asks for silent notifications about changes made by other devices, once for each account.
    func subscribe() async throws

    /// One page of changes; `nil` starts from the beginning. Deletions are not complete after an expired token, so the
    /// absence of a record never means its deletion. The record with the identifier of the zone is not included, and
    /// `chunks` cannot be listed.
    func changes(in zone: CloudZone, since token: Data?) async throws -> CloudPage

    /// Saves all records, or none. Returns the new system fields by name, or what is wrong with each record; the
    /// records that only share the request with a wrong one get `refusedWithBatch`. An error of the whole request, such
    /// as `storageFull` or `tooLarge`, is thrown. Names must not repeat. Chunks are saved by `saveChunk`.
    func save(
        _ records: [CloudRecord], in zone: CloudZone, policy: SavePolicy
    ) async throws -> [String: Result<Data, CloudError>]

    /// Saves a sealed chunk from a file. A chunk with this name is replaced. Full progress is not a confirmation.
    func saveChunk(_ file: URL, name: String, progress: @escaping @Sendable (Double) -> Void) async throws

    /// Returns a temporary file with the sealed chunk; the caller moves it away at once.
    func loadChunk(_ name: String, progress: @escaping @Sendable (Double) -> Void) async throws -> URL

    /// One record, `nil` when the zone does not have it. Not for chunks.
    func record(_ name: String, in zone: CloudZone) async throws -> CloudRecord?

    /// Which of the records exist. Loads no content.
    func existing(_ names: [String], in zone: CloudZone) async throws -> Set<String>

    /// Deletes all records, or none. A missing record is a success.
    func delete(_ names: [String], in zone: CloudZone) async throws

    /// Where chunks are sent instead of `saveChunk`, so that the upload does not need the app. `nil` where it runs only
    /// with the app.
    var backgroundUploads: (any BackgroundUploads)? { get }
}

extension CloudDatabase {
    public var backgroundUploads: (any BackgroundUploads)? { nil }
}

/// A sealed record as it is in iCloud.
public struct CloudRecord: Equatable, Sendable {
    public var name: String
    public var sealed: Data
    /// The state of the content of an entry: 0 uploading, 1 complete, 2 removed. `nil` for other records.
    public var content: Int?
    /// The version of the record on the server, opaque. `nil` for a record that was never saved.
    public var systemFields: Data?

    public init(name: String, sealed: Data, content: Int? = nil, systemFields: Data? = nil) {
        self.name = name
        self.sealed = sealed
        self.content = content
        self.systemFields = systemFields
    }
}

public struct CloudPage: Equatable, Sendable {
    public var records: [CloudRecord]
    public var deletedNames: [String]
    /// Continues after this page.
    public var token: Data
    public var hasMore: Bool

    public init(records: [CloudRecord], deletedNames: [String], token: Data, hasMore: Bool) {
        self.records = records
        self.deletedNames = deletedNames
        self.token = token
        self.hasMore = hasMore
    }
}

public enum SavePolicy: Sendable {
    /// Refuses with `conflict` when the server has another version than the one in `systemFields`.
    case ifServerRecordUnchanged
    /// Replaces whatever the server has. Only for records that are the same on all devices.
    case allKeys
}

/// Errors sorted by what the sync does about them. They carry only codes and sealed data.
public enum CloudError: Error, Equatable {
    case offline
    /// The request did not move for so long that it was given up. Only `SyncEngine` throws it.
    case stalled
    /// The server asks to wait, possibly for the given number of seconds.
    case throttled(after: Double?)
    /// The iCloud storage of the user is full.
    case storageFull
    /// The request has too many records or bytes; a smaller one may pass.
    case tooLarge
    case notSignedIn
    /// There is an account, but it is not ready. Nothing may be concluded from it, only waited.
    case accountUnavailable
    case tokenExpired
    case zoneMissing
    /// The user removed the data of the app in the iCloud settings.
    case zoneDeletedByUser
    /// The server has another version, this one.
    case conflict(CloudRecord)
    case notFound
    /// The code is that of `CKError`.
    case other(code: Int)

    /// Nothing is wrong with this record, but another one in the same request was refused. It is sent again.
    public static let refusedWithBatch = CloudError.other(code: 22)
}

extension CloudError {
    /// Nothing more can be sent, whatever it is.
    var stopsSync: Bool {
        switch self {
        case .storageFull, .notSignedIn, .zoneMissing, .zoneDeletedByUser: true
        default: false
        }
    }

    var asksToWait: Bool {
        switch self {
        case .offline, .stalled, .throttled, .accountUnavailable: true
        default: false
        }
    }

    /// The code of `CKError`, for the message.
    public var code: Int {
        switch self {
        case .offline, .stalled: 4
        case .throttled: 7
        case .storageFull: 25
        case .tooLarge: 27
        case .notSignedIn: 9
        case .accountUnavailable: 36
        case .tokenExpired: 21
        case .zoneMissing: 26
        case .zoneDeletedByUser: 28
        case .conflict: 14
        case .notFound: 11
        case .other(let code): code
        }
    }
}
