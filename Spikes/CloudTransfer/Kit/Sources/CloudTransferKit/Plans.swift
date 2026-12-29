import Foundation

/// One made-up file split into chunks. The uploading device publishes it as the manifest once all chunks are uploaded.
public struct TransferPlan: Codable, Equatable, Sendable {
    public let id: String
    public let seed: UInt64
    public let totalBytes: Int
    public let chunkSize: Int

    public init(
        id: String = UUID().uuidString, seed: UInt64 = .random(in: 0...UInt64.max), totalBytes: Int, chunkSize: Int
    ) {
        precondition(totalBytes > 0 && chunkSize > 0)
        self.id = id
        self.seed = seed
        self.totalBytes = totalBytes
        self.chunkSize = chunkSize
    }

    public var chunkCount: Int { (totalBytes + chunkSize - 1) / chunkSize }

    public func size(ofChunk index: Int) -> Int { min(chunkSize, totalBytes - index * chunkSize) }

    /// Every upload has its own names, so chunks of an older upload can never be mistaken for the new ones.
    public func name(ofChunk index: Int) -> String { "\(id)-\(index)" }

    public func chunk(_ index: Int) -> Data {
        MadeUpData.bytes(count: size(ofChunk: index), seed: seed, stream: UInt64(index))
    }
}

/// The two kinds of small records needed by the first sync.
public enum RecordKind: String, CaseIterable, Codable, Sendable {
    case entries
    case thumbnails
}

public struct SmallRecord: Equatable, Sendable {
    public let name: String
    public let data: Data

    public init(name: String, data: Data) {
        self.name = name
        self.data = data
    }
}

/// The made-up catalog. It is the same on all devices, so the loading device can check it without a manifest.
public struct CatalogPlan: Codable, Equatable, Sendable {
    public let itemCount: Int
    public let entryBytes: Int
    public let thumbnailBytes: Int

    /// The default sizes are estimates: an encrypted entry with a name, and a small JPEG or HEIC thumbnail.
    public init(itemCount: Int = 10_000, entryBytes: Int = 600, thumbnailBytes: Int = 20 * 1024) {
        self.itemCount = itemCount
        self.entryBytes = entryBytes
        self.thumbnailBytes = thumbnailBytes
    }

    public func bytes(of kind: RecordKind) -> Int { kind == .entries ? entryBytes : thumbnailBytes }

    public func record(_ kind: RecordKind, _ index: Int) -> SmallRecord {
        let seed: UInt64 = kind == .entries ? 1 : 2
        return SmallRecord(
            name: "item-\(index)",
            data: MadeUpData.bytes(count: bytes(of: kind), seed: seed, stream: UInt64(index))
        )
    }

    /// The index of a record that belongs to the catalog and has the right content.
    public func index(of record: SmallRecord, kind: RecordKind) -> Int? {
        guard record.name.hasPrefix("item-"), let index = Int(record.name.dropFirst(5)),
            (0..<itemCount).contains(index), self.record(kind, index) == record
        else { return nil }
        return index
    }

    /// Batches stay well under the CloudKit guidelines of 400 records and 2 MB per request.
    func batchSize(of kind: RecordKind) -> Int { min(200, max(1, 1_000_000 / bytes(of: kind))) }

    func batchCount(of kind: RecordKind) -> Int { (itemCount + batchSize(of: kind) - 1) / batchSize(of: kind) }

    var batchCount: Int { batchCount(of: .entries) + batchCount(of: .thumbnails) }

    /// All entries come first, thumbnails follow.
    func batch(_ number: Int) -> (kind: RecordKind, items: Range<Int>) {
        let entryBatches = batchCount(of: .entries)
        let kind: RecordKind = number < entryBatches ? .entries : .thumbnails
        let start = (kind == .entries ? number : number - entryBatches) * batchSize(of: kind)
        return (kind, start..<min(start + batchSize(of: kind), itemCount))
    }
}
