import Foundation
import Synchronization

@testable import CloudTransferKit

/// CloudKit in memory, with failures prepared by the test.
actor FakeStore: CloudStore {
    var chunks: [String: Data] = [:]
    var manifest: TransferPlan?
    var testSet: TestSet?
    var records: [RecordKind: [SmallRecord]] = [:]
    private var positions: [RecordKind: [String: Int]] = [:]
    /// Names in the order of successful saves; a repeated name means repeated work.
    var saves: [String] = []
    var loads: [String] = []

    /// Errors thrown one by one before calls with the given name succeed.
    var failures: [String: [StoreError]] = [:]
    /// The storage is full once it holds this many chunks.
    var capacity = Int.max
    /// Cancels the running task after this many saved chunks, like a pause at an unlucky moment.
    var onSave: (@Sendable (Int) -> Void)?
    var pageSize = 400

    func set(failures: [String: [StoreError]]) { self.failures = failures }
    func set(capacity: Int) { self.capacity = capacity }
    func set(onSave: (@Sendable (Int) -> Void)?) { self.onSave = onSave }
    func damage(_ name: String) { chunks[name]?[0] ^= 1 }
    func remove(_ name: String) { chunks[name] = nil }
    func replaceRecord(_ kind: RecordKind, at index: Int, with record: SmallRecord) { records[kind]?[index] = record }

    private func failIfPrepared(_ name: String) throws {
        guard var errors = failures[name], !errors.isEmpty else { return }
        let error = errors.removeFirst()
        failures[name] = errors
        throw error
    }

    func saveChunk(_ data: Data, name: String) async throws {
        try Task.checkCancellation()
        try failIfPrepared(name)
        guard chunks.count < capacity || chunks[name] != nil else { throw StoreError.storageFull("quota") }
        chunks[name] = data
        saves.append(name)
        onSave?(saves.count)
    }

    func loadChunk(name: String) async throws -> Data {
        try failIfPrepared(name)
        loads.append(name)
        guard let data = chunks[name] else { throw StoreError.missing(name) }
        return data
    }

    func saveManifest(_ plan: TransferPlan) async throws {
        try failIfPrepared("manifest")
        manifest = plan
    }

    func saveTestSet(_ set: TestSet) async throws { testSet = set }

    func saveRecords(_ new: [SmallRecord], kind: RecordKind) async throws {
        try failIfPrepared(kind.rawValue)
        for record in new {
            if let position = positions[kind]?[record.name] {
                records[kind]?[position] = record
            } else {
                positions[kind, default: [:]][record.name] = records[kind]?.count ?? 0
                records[kind, default: []].append(record)
            }
        }
    }

    func loadPage(kind: RecordKind, after cursor: Data?) async throws -> RecordPage {
        try failIfPrepared(kind.rawValue)
        let all = records[kind] ?? []
        let start = cursor.flatMap { Int(String(bytes: $0, encoding: .utf8) ?? "") } ?? 0
        let end = min(start + pageSize, all.count)
        return RecordPage(records: Array(all[start..<end]), cursor: Data("\(end)".utf8), hasMore: end < all.count)
    }
}

/// Collects values from callbacks that run on any thread.
final class Collected<Value: Sendable>: Sendable {
    private let storage = Mutex<[Value]>([])
    var values: [Value] { storage.withLock { $0 } }
    func add(_ value: Value) { storage.withLock { $0.append(value) } }
}
