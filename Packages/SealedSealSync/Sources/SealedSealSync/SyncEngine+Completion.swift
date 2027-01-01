import SealedSealCore
import SealedSealStorage

/// The last look before the only copy of a file may be released: whether iCloud really has all chunks it confirmed. They
/// may have been sent to another account, or to a zone that was deleted since.
extension SyncEngine {
    /// The entries of files whose chunks are all confirmed. Several in one request and in random order, so that the server
    /// does not learn which entry belongs to which chunks. Only after iCloud was asked for the chunks once more, because
    /// from then on this device may release its copy.
    func completeContents() async throws {
        var skipped: Set<FileID> = []
        while true {
            let ids = try await store.contentsToComplete().filter { !skipped.contains($0) }.shuffled()
            if ids.isEmpty { return }
            let asked = ids.prefix(limit(in: .catalog)).filter {
                recordNames[$0].map { !refused.contains($0) } ?? false
            }
            skipped.formUnion(ids.prefix(limit(in: .catalog)).filter { !asked.contains($0) })
            let found = asked.isEmpty ? [] : try await filesFoundInCloud(Array(asked))
            skipped.formUnion(asked.filter { !found.contains($0) })
            if found.isEmpty { continue }
            // The question may take long and a change must not wait for it, so the entries are read only now.
            let left = try await withCatalog { try await complete(asked.filter(found.contains)) }
            skipped.formUnion(left)
        }
    }

    /// To be called after each confirmed chunk. A whole file does not wait for the others, only a moment for those that end
    /// at nearly the same time.
    func chunkConfirmed(of id: FileID) {
        hasConfirmedChunk = true
        if recordNames[id] != nil, publisher.isWhole(id) { startCycleSoon() }
    }

    /// Returns the files whose entries cannot be sent now.
    private func complete(_ ids: [FileID]) async throws -> [FileID] {
        var records: [OutgoingRecord] = []
        var contents: [String: FileID] = [:]
        var left: [FileID] = []
        for id in ids {
            do {
                if let name = recordNames[id], let record = try await store.completedEntry(name, of: id) {
                    records.append(record)
                    contents[name] = id
                } else {
                    left.append(id)
                }
            } catch StorageError.itemNotFound, StorageError.chunksNotConfirmed {
                // Deleted or changed since iCloud was asked.
                left.append(id)
            }
        }
        if !records.isEmpty { try await send(records, completing: contents) }
        return left
    }

    /// Those of the files, whose chunks are all confirmed, that iCloud has whole. What it does not have waits to be sent
    /// again. No content is loaded.
    func filesFoundInCloud(_ ids: [FileID]) async throws -> Set<FileID> {
        let counts = try await store.chunkCounts(of: ids)
        // In an order that does not tell the server which chunks were sent last.
        let names = counts.flatMap { id, count in (0..<count).map { Self.chunkName($0, of: id) } }.shuffled()
        let found: Set<String>
        do {
            found = try await existing(names, in: .chunks)
            try await checkAnswerCounts()
        } catch let error as CloudError where !error.stopsSync {
            // Nothing is completed now, but the rest of the cycle goes on.
            publisher.update { $0.failure = .cloud(code: error.code) }
            retryLater()
            return []
        }
        var complete: Set<FileID> = []
        for (id, count) in counts {
            let missing = (0..<count).filter { !found.contains(Self.chunkName($0, of: id)) }
            if missing.isEmpty {
                complete.insert(id)
                sentAgain.remove(id)
            } else if sentAgain.insert(id).inserted {
                try await store.chunksNotFound(missing, of: id)
            } else {
                // Sent again and still not there: the next cycle asks once more before it sends them for the third time.
                sentAgain.remove(id)
                publisher.update { $0.failure = .cloud(code: CloudError.notFound.code) }
            }
        }
        return complete
    }
}
