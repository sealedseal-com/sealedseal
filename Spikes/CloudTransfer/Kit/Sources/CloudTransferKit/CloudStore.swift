import Foundation

/// What the spike needs from CloudKit. Saving something that already exists replaces it, so repeating a save is safe.
/// Implementations throw `StoreError`, or `CancellationError` when the task was cancelled.
public protocol CloudStore: Sendable {
    func saveChunk(_ data: Data, name: String) async throws
    func loadChunk(name: String) async throws -> Data
    /// Marks the upload as complete for other devices.
    func saveManifest(_ plan: TransferPlan) async throws
    /// Tells the other device that everything for its measurement is ready.
    func saveTestSet(_ set: TestSet) async throws
    func saveRecords(_ records: [SmallRecord], kind: RecordKind) async throws
    /// Loads the next page; `nil` starts from the beginning.
    func loadPage(kind: RecordKind, after cursor: Data?) async throws -> RecordPage
}

public struct RecordPage: Sendable {
    public let records: [SmallRecord]
    public let cursor: Data
    public let hasMore: Bool

    public init(records: [SmallRecord], cursor: Data, hasMore: Bool) {
        self.records = records
        self.cursor = cursor
        self.hasMore = hasMore
    }
}

/// Errors sorted by what the transfer should do about them. The text is only for the log.
public enum StoreError: Error, Equatable, Sendable {
    /// No connection. Waits as long as needed.
    case network(String)
    /// The server asked to slow down. Waits as long as needed, at least the given number of seconds.
    case throttled(after: TimeInterval?, String)
    /// Unclear or possibly passing. Retried a limited number of times.
    case temporary(String)
    /// The content does not match its hash. Retried a limited number of times.
    case damaged(String)
    /// iCloud storage is full. Pauses; nothing is discarded and Resume continues.
    case storageFull(String)
    case missing(String)
    case permanent(String)
}
