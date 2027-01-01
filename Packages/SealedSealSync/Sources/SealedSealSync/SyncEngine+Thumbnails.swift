import Foundation
import SealedSealCore
import SealedSealStorage

extension SyncEngine {
    /// Each is sent as a new record first. When iCloud has another one, the store decides which of them stays.
    func sendThumbnails() async throws {
        var position: Int64 = 0
        /// The versions in iCloud that are to be replaced.
        var bases: [String: Data] = [:]
        while true {
            let waiting = try await store.nextThumbnails(
                after: position, limit: limit(in: .thumbnails), maxBytes: configuration.maxBatchBytes)
            guard let last = waiting.last else { return }
            var records = waiting.filter { !refused.contains($0.name) }
            if records.isEmpty {
                position = last.sequence
                continue
            }
            for index in records.indices { records[index].systemFields = bases[records[index].name] }
            let first = try await store.willSendThumbnails(records)
            let (saved, conflicts) = try await save(records, in: .thumbnails)
            try await store.confirm(records, systemFields: saved, ifSuspensionsAre: suspensions)
            guard !conflicts.isEmpty else { continue }
            let received = conflicts.values.reduce(into: [FileID: Data]()) { received, record in
                if let id = FileID(hex: record.name) { received[id] = record.sealed }
            }
            let (kept, hasReplaced) = try await store.resolveThumbnails(
                received, insteadOf: records, first: first, ifSuspensionsAre: suspensions)
            for id in kept { bases[id.hex] = conflicts[id.hex]?.systemFields }
            if hasReplaced { publisher.update { $0.replacedThumbnailVersion += 1 } }
        }
    }
}
