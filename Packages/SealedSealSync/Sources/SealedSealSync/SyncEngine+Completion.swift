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
            var records: [OutgoingRecord] = []
            var contents: [String: FileID] = [:]
            for id in ids.prefix(limit(in: .catalog)) {
                guard let name = recordNames[id], !refused.contains(name),
                    let record = try await store.completedEntry(name, of: id)
                else {
                    skipped.insert(id)
                    continue
                }
                records.append(record)
                contents[name] = id
            }
            let found = records.isEmpty ? [] : try await filesFoundInCloud(Array(contents.values))
            skipped.formUnion(contents.values.filter { !found.contains($0) })
            contents = contents.filter { found.contains($0.value) }
            records.removeAll { contents[$0.name] == nil }
            if !records.isEmpty { try await send(records, completing: contents) }
        }
    }

    /// Those of the files, whose chunks are all confirmed, that iCloud has whole. What it does not have waits to be sent
    /// again. No content is loaded.
    func filesFoundInCloud(_ ids: [FileID]) async throws -> Set<FileID> {
        let counts = try await store.chunkCounts(of: ids)
        // In an order that does not tell the server which chunks were sent last.
        let names = counts.flatMap { id, count in (0..<count).map { Self.chunkName($0, of: id) } }.shuffled()
        let found: Set<String>
        do { found = try await existingChunks(names) } catch let error as CloudError where !error.stopsSync {
            // Nothing is completed now, but the rest of the cycle goes on.
            publisher.update { $0.failure = .cloud(code: error.code) }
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

    private func existingChunks(_ names: [String]) async throws -> Set<String> {
        let cloud = cloud
        var found: Set<String> = []
        var rest = names[...]
        while !rest.isEmpty {
            let batch = Array(rest.prefix(batchLimit(in: .chunks)))
            do {
                found.formUnion(try await request { try await cloud.existing(batch, in: .chunks) })
                rest = rest.dropFirst(batch.count)
            } catch CloudError.tooLarge where batch.count > 1 {
                batchLimits[.chunks] = batch.count / 2
            }
        }
        return found
    }

    static func chunkName(_ index: Int, of id: FileID) -> String { "\(id.hex)-\(index)" }
}
