import Foundation
import SealedSealCore
import SealedSealStorage
import Synchronization

private struct RemoteChunk: Hashable {
    let file: FileID
    let index: Int
}

/// What is known about files that other devices are uploading. Only in memory and only for display.
struct ElsewhereState {
    /// The files and folders the user can see.
    fileprivate var shown: Set<FileID> = []
    fileprivate var task: Task<Void, Never>?
    /// The chunks iCloud had once. Nobody asks for them again.
    fileprivate var found: [FileID: Set<Int>] = [:]
    fileprivate var bytes: [FileID: Int64] = [:]
    /// Of the confirmations when `found` began. Another number means other zones or another account.
    fileprivate var suspensions: Int?
    fileprivate var round = 0
    /// The round in which each file was asked about.
    fileprivate var askedIn: [FileID: Int] = [:]
    /// When iCloud last did not have a chunk of the file. Only a chunk found soon after that has just arrived.
    fileprivate var missedAt: [FileID: Date] = [:]
    fileprivate var movedAt: [FileID: Date] = [:]
    /// Stops the icons in time, because the next question may be far away.
    fileprivate var motionEnd: Task<Void, Never>?
    fileprivate var failures = 0
    /// Files with all chunks in iCloud whose entry has not come, how many times it was looked for, and the next round for it.
    fileprivate var whole: Set<FileID> = []
    fileprivate var looks = 0
    fileprivate var nextLook = 0
}

/// Shows how far other devices are with their uploads (#245): asks iCloud from time to time which chunks it has, without
/// loading them. It is not a part of a cycle, so nothing waits for it, and it waits for the cycles itself.
///
/// The answers are never stored, confirm nothing and start no download. For that the entry must say that the file is whole.
extension SyncEngine {
    /// The files and folders the user can see now. Nothing is asked about the others. A vault that locks forgets them.
    public func setShown(_ ids: Set<FileID>) {
        elsewhere.shown = ids
        watchElsewhere()
    }

    private var mayAskElsewhere: Bool {
        vault != nil && !elsewhere.shown.isEmpty && !isPaused && !hasLeft && publisher.stop == nil
    }

    /// To be called when there may be something to ask about. The questions end by themselves, always only after the wait
    /// that follows the last one, so that a new start never makes them more frequent.
    func watchElsewhere() {
        guard mayAskElsewhere, elsewhere.task == nil else { return }
        elsewhere.task = Task { [weak self, sleep] in
            while let wait = await self?.askElsewhere(), (try? await sleep(wait)) != nil {}
        }
    }

    func stopWatchingElsewhere() async {
        let task = elsewhere.task
        elsewhere.task = nil
        task?.cancel()
        await task?.value
        elsewhere.movedAt = [:]
        showElsewhere()
    }

    /// The vault has locked or is another one. A wait asked for by the server goes on.
    func forgetElsewhere() {
        var new = ElsewhereState()
        (new.task, new.round, new.failures) = (elsewhere.task, elsewhere.round, elsewhere.failures)
        new.motionEnd = elsewhere.motionEnd
        elsewhere = new
        showElsewhere()
    }

    /// One round. Returns the seconds to the next one, `nil` when there is nothing to ask about.
    private func askElsewhere() async -> Double? {
        showElsewhere()
        // The catalog and the thumbnails go first.
        await cycle?.value
        guard !Task.isCancelled else { return nil }
        guard mayAskElsewhere, let vault else { return endWatchingElsewhere() }
        let interval = configuration.elsewhereInterval
        // What the server asked of any request applies to these too.
        if let end = publisher.throttledUntil, end > now() { return max(interval, end.timeIntervalSince(now())) }
        do {
            let suspensions = try await store.suspensions
            let files = try await vault.uploadsElsewhere(shown: elsewhere.shown)
            // Locked meanwhile, and perhaps unlocked again.
            guard self.vault === vault else { return interval }
            forgetFinished(except: files, suspensions)
            guard files.contains(where: \.isShown) else { return endWatchingElsewhere() }
            elsewhere.round += 1
            for _ in 0..<configuration.elsewhereRequests {
                let chunks = nextChunks(of: files)
                if chunks.isEmpty { break }
                let found = try await existing(chunks)
                guard self.vault === vault, try await store.suspensions == suspensions else { return interval }
                record(found, of: chunks, files)
                // More at once only while it catches up with what was sent before.
                guard found.count == chunks.count, cycle == nil, mayAskElsewhere else { break }
            }
            elsewhere.failures = 0
            showElsewhere()
            lookForEntries(of: files)
            return interval
        } catch {
            return wait(after: error)
        }
    }

    private func endWatchingElsewhere() -> Double? {
        elsewhere.task = nil
        elsewhere.movedAt = [:]
        showElsewhere()
        return nil
    }

    private func forgetFinished(except files: [UploadElsewhere], _ suspensions: Int) {
        if elsewhere.suspensions != suspensions {
            (elsewhere.found, elsewhere.bytes, elsewhere.missedAt, elsewhere.movedAt) = ([:], [:], [:], [:])
            elsewhere.suspensions = suspensions
        }
        let ids = Set(files.map(\.id))
        elsewhere.found = elsewhere.found.filter { ids.contains($0.key) }
        elsewhere.bytes = elsewhere.bytes.filter { ids.contains($0.key) }
        elsewhere.askedIn = elsewhere.askedIn.filter { ids.contains($0.key) }
        elsewhere.missedAt = elsewhere.missedAt.filter { ids.contains($0.key) }
        elsewhere.movedAt = elsewhere.movedAt.filter { ids.contains($0.key) }
        showElsewhere()
    }

    /// At most one request of chunks nobody has found yet, from the start of each file, because they are sent roughly in
    /// that order. Files that have waited longest go first, and a large one leaves room for the others.
    private func nextChunks(of files: [UploadElsewhere]) -> Set<RemoteChunk> {
        let limit = batchLimit(in: .chunks)
        let waiting = files.filter { $0.isShown && (elsewhere.found[$0.id]?.count ?? 0) < $0.chunkCount }.shuffled()
            .sorted { elsewhere.askedIn[$0.id] ?? 0 < elsewhere.askedIn[$1.id] ?? 0 }
        var chunks: Set<RemoteChunk> = []
        for share in [32, limit] {
            for file in waiting where chunks.count < limit {
                let found = elsewhere.found[file.id] ?? []
                let missing = (0..<file.chunkCount).lazy.filter { !found.contains($0) }
                for index in missing.prefix(share) where chunks.count < limit {
                    chunks.insert(RemoteChunk(file: file.id, index: index))
                }
            }
        }
        return chunks
    }

    /// One attempt without the usual repeating, which would show a pause of the whole sync.
    private func existing(_ chunks: Set<RemoteChunk>) async throws -> Set<RemoteChunk> {
        let cloud = cloud
        let byName = Dictionary(uniqueKeysWithValues: chunks.map { (Self.chunkName($0.index, of: $0.file), $0) })
        // In an order that does not tell the server which files belong together.
        let names = byName.keys.shuffled()
        let limit = configuration.answerLimit
        do {
            let ask = { @Sendable in try await cloud.existing(names, in: .chunks) }
            let found = try await Watchdog(sleep: sleep).run(ask, limit: { limit })
            return Set(found.compactMap { byName[$0] })
        } catch CloudError.tooLarge where names.count > 1 {
            batchLimits[.chunks] = names.count / 2
            throw CloudError.tooLarge
        }
    }

    private func record(_ found: Set<RemoteChunk>, of chunks: Set<RemoteChunk>, _ files: [UploadElsewhere]) {
        let now = now()
        let foundIn = Dictionary(grouping: found, by: \.file)
        let missedIn = Set(chunks.subtracting(found).map(\.file))
        let asked = Set(chunks.map(\.file))
        for file in files where asked.contains(file.id) {
            let id = file.id
            elsewhere.askedIn[id] = elsewhere.round
            if let new = foundIn[id] {
                let all = elsewhere.found[id, default: []].union(new.map(\.index))
                (elsewhere.found[id], elsewhere.bytes[id]) = (all, file.bytes(of: all))
                let missed = elsewhere.missedAt[id] ?? .distantPast
                if now.timeIntervalSince(missed) < configuration.elsewherePatience { elsewhere.movedAt[id] = now }
            }
            if missedIn.contains(id) { elsewhere.missedAt[id] = now }
        }
    }

    /// Without what has not grown for a while: nobody knows whether the other device is still working.
    private func showElsewhere() {
        let now = now()
        elsewhere.movedAt = elsewhere.movedAt.filter {
            now.timeIntervalSince($0.value) < configuration.elsewherePatience
        }
        let (bytes, moving) = (elsewhere.bytes, Set(elsewhere.movedAt.keys))
        publisher.update { ($0.uploadsElsewhere, $0.movingElsewhere) = (bytes, moving) }
        endMotionInTime()
    }

    /// Independent of the questions, which may wait for the server or for a long cycle.
    private func endMotionInTime() {
        guard let first = elsewhere.movedAt.values.min() else {
            elsewhere.motionEnd?.cancel()
            return elsewhere.motionEnd = nil
        }
        guard elsewhere.motionEnd == nil else { return }
        // A second later, so that a round at the same time does it itself.
        let wait = configuration.elsewherePatience - now().timeIntervalSince(first) + 1
        elsewhere.motionEnd = Task { [weak self, sleep] in
            guard (try? await sleep(wait)) != nil else { return }
            await self?.motionMayHaveEnded()
        }
    }

    private func motionMayHaveEnded() {
        guard !Task.isCancelled else { return }
        elsewhere.motionEnd = nil
        showElsewhere()
    }

    /// The last chunk is there, so the entry should follow soon. A notification about it may be late or never come. The
    /// other device may also have been closed before it sent the entry, so each further look waits twice as long.
    private func lookForEntries(of files: [UploadElsewhere]) {
        let whole = Set(files.filter { $0.isShown && elsewhere.found[$0.id]?.count == $0.chunkCount }.map(\.id))
        if !whole.isSubset(of: elsewhere.whole) { (elsewhere.looks, elsewhere.nextLook) = (0, elsewhere.round) }
        elsewhere.whole = whole
        guard !whole.isEmpty, elsewhere.round >= elsewhere.nextLook else { return }
        let longest = Int(configuration.interval / configuration.elsewhereInterval)
        elsewhere.nextLook = elsewhere.round + min(1 << min(elsewhere.looks, 16), longest)
        elsewhere.looks += 1
        startCycle()
    }

    private func wait(after error: any Error) -> Double {
        let interval = configuration.elsewhereInterval
        // Without a connection nothing reached the server.
        if error as? CloudError == .offline { return interval }
        elsewhere.failures += 1
        let delay = min(interval * pow(2, Double(min(elsewhere.failures, 16))), configuration.interval)
        guard case CloudError.throttled(let after) = error else { return delay }
        return max(delay, after ?? 0)
    }
}
