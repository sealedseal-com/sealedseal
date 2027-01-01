import Foundation

/// What is in the trash at one moment, for emptying it later. What comes there afterwards is not part of it.
public struct TrashContents: Sendable, Equatable {
    /// The items that were moved to the trash themselves, without what is only inside them, the newest first.
    public let items: [FileID]
    /// The size of all files, also of those in folders.
    public let size: Int64
    /// Everything in the trash, with the time it was moved there by itself.
    private let trashedAt: [FileID: Date?]

    /// - Parameter inside: Everything in the folders among `items`. Repeated entries count once.
    public init(items: [CatalogEntry], inside: [CatalogEntry]) {
        self.items = items.map(\.id)
        let all = Dictionary((items + inside).map { ($0.id, $0) }) { first, _ in first }
        trashedAt = all.mapValues(\.trashedAt)
        size = all.values.reduce(0) { $0 + ($1.layout?.plaintextLength ?? 0) }
    }

    /// Whether the entry was in the trash and has not been restored since, not even when it is there again.
    public func contains(_ entry: CatalogEntry) -> Bool {
        guard let known = trashedAt[entry.id] else { return false }
        // Only part of a folder, so the folder decides.
        guard let known else { return true }
        // Storing rounds a date by less than a microsecond.
        return entry.trashedAt.map { abs($0.timeIntervalSince(known)) < 0.001 } ?? false
    }
}
