import Foundation
import SealedSealCore
import SealedSealStorage
import Synchronization

/// What is known about the attempts to save one batch. A request is repeated by itself when its answer does not come,
/// so the last answer alone does not say whether an earlier attempt was stored.
final class SaveAttempts: Sendable {
    private let counts = Mutex((sent: 0, refused: 0))

    func send(
        _ save: () async throws -> [String: Result<Data, CloudError>]
    ) async throws -> [String: Result<Data, CloudError>] {
        counts.withLock { $0.sent += 1 }
        do {
            let results = try await save()
            // A batch is stored whole or not at all.
            let isRefused = results.values.allSatisfy { result in
                if case .failure(let error) = result { error != .offline } else { false }
            }
            if isRefused { counts.withLock { $0.refused += 1 } }
            return results
        } catch let error as CloudError {
            // A server that asks to wait has not started with the request.
            if case .throttled = error { counts.withLock { $0.refused += 1 } }
            if error.isRefusal { counts.withLock { $0.refused += 1 } }
            throw error
        }
    }

    /// Whether iCloud certainly stored nothing in any of them.
    var storedNothing: Bool { counts.withLock { $0.sent == $0.refused } }
}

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
            let attempts = SaveAttempts()
            let saved: [String: Data]
            let conflicts: [String: CloudRecord]
            do {
                (saved, conflicts) = try await save(records, in: .thumbnails, attempts: attempts)
            } catch {
                if attempts.storedNothing { try? await store.thumbnailsWereNotStored(records, first: first) }
                throw error
            }
            try await store.confirm(records, systemFields: saved, ifSuspensionsAre: suspensions)
            if attempts.storedNothing { try await store.thumbnailsWereNotStored(records, first: first) }
            guard !conflicts.isEmpty else { continue }
            let received = conflicts.values.reduce(into: [FileID: Data]()) { received, record in
                if let id = FileID(hex: record.name) { received[id] = record.sealed }
            }
            let (kept, hasReplaced) = try await store.resolveThumbnails(received, ifSuspensionsAre: suspensions)
            for id in kept { bases[id.hex] = conflicts[id.hex]?.systemFields }
            if hasReplaced { publisher.update { $0.replacedThumbnailVersion += 1 } }
        }
    }
}
