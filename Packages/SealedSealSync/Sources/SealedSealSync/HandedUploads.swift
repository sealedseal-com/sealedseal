import Foundation
import SealedSealCore
import SealedSealStorage
import Synchronization

/// The chunks of one operation until all of them are settled.
final class Delivery: Sendable {
    private struct State {
        var rest: [Handover.Chunk]
        var handover: Handover?
        var isReplaced = false
    }

    /// Whether the chunks may be sent over cellular data. The same for all of them.
    let allowsCellular: Bool
    private let state: Mutex<State>

    init(_ chunks: [Handover.Chunk], _ handover: Handover?, allowsCellular: Bool) {
        self.allowsCellular = allowsCellular
        state = Mutex(State(rest: chunks, handover: handover))
    }

    /// The rule about cellular data has changed for some of the chunks, so they go into other operations when this one has
    /// ended.
    var isReplaced: Bool {
        get { state.withLock { $0.isReplaced } }
        set { state.withLock { $0.isReplaced = newValue } }
    }

    /// Not confirmed yet.
    var rest: [Handover.Chunk] { state.withLock { $0.rest } }

    /// The operation whose end is not known.
    var handover: Handover? {
        get { state.withLock { $0.handover } }
        set { state.withLock { $0.handover = newValue } }
    }

    /// `false` when it was replaced meanwhile, so the operation must not start. In one step with the question, so that
    /// whoever replaces it later has an operation to cancel.
    func begin(_ handover: Handover) -> Bool {
        state.withLock {
            guard !$0.isReplaced else { return false }
            $0.handover = handover
            return true
        }
    }

    func settle(_ chunk: Handover.Chunk) { state.withLock { $0.rest.removeAll { $0 == chunk } } }
}

/// Whether anything is being sent. An operation that stands may only wait for its turn in the system, and that can take
/// hours, so only a standstill of all of them counts.
private final class SendingWatch: Sendable {
    private struct State {
        var best: [String: Double] = [:]
        var quiet = 0.0
        var moves: Int
    }

    private let publisher: StatePublisher
    private let state: Mutex<State>

    init(_ publisher: StatePublisher) {
        self.publisher = publisher
        state = Mutex(State(moves: publisher.moves(.up)))
    }

    func isNew(_ part: Double, of name: String) -> Bool {
        state.withLock {
            guard part > $0.best[name, default: 0] else { return false }
            $0.best[name] = part
            return true
        }
    }

    /// To be called instead of `isStuck` while the operation cannot move.
    func rest() { state.withLock { $0.quiet = 0 } }

    /// Never while the app is away: it may run only for a moment, too short to hand the chunks over again.
    func isStuck(limit: Double, at date: Date) -> Bool {
        guard !publisher.isAway else { return false }
        let moves = publisher.moves(.up)
        let quiet = state.withLock {
            $0.quiet = $0.moves == moves ? $0.quiet + Watchdog.step : 0
            $0.moves = moves
            return $0.quiet
        }
        publisher.checkMotion(.up, quiet: quiet, at: date)
        return quiet >= limit
    }
}

/// Uploads where the system goes on with them without the app. Everything that waits is handed over at once, because a
/// suspended app cannot add anything. The rules are in docs/superpowers/plans/2026-12-31-background-uploads.md.
extension SyncEngine {
    /// Seconds after attaching to an operation in which the system repeats what it reported before.
    private static let repeatedReports = 5.0

    /// First finds out what happened with the operations handed over before, then hands over the rest.
    func handOverWaiting(to uploads: any BackgroundUploads) async throws {
        let (signals, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        uploadSignal = signal
        defer { uploadSignal = nil }
        let handovers = try await store.handovers()
        for handover in handovers { hold(handover.chunks) }
        // By whether the chunks may be sent over cellular data.
        var running: [Bool: Int] = [:]
        for handover in handovers { running[handover.allowsCellular, default: 0] += 1 }
        if !handovers.isEmpty { try await showHanded() }
        // Small files go first and never wait for the large ones.
        let empty = [true, false].map { UploadQueue(allowsCellular: $0) }
        var queues = empty
        // The tasks return what they may send, or `nil` when there may be new files.
        try await withThrowingTaskGroup(of: Bool?.self) { group in
            for handover in handovers {
                let delivery = Delivery(handover.chunks, handover, allowsCellular: handover.allowsCellular)
                group.addTask { try await self.deliver(delivery, by: uploads) }
            }
            group.addTask { await Self.next(of: signals) }
            while true {
                for index in queues.indices {
                    let allowsCellular = queues[index].allowsCellular
                    while maySend, running[allowsCellular, default: 0] < limit(allowsCellular, running) {
                        guard let chunks = try await nextChunks(&queues[index]) else { break }
                        let delivery = Delivery(chunks, nil, allowsCellular: allowsCellular)
                        group.addTask { try await self.deliver(delivery, by: uploads) }
                        running[allowsCellular, default: 0] += 1
                    }
                }
                if running.values.allSatisfy({ $0 == 0 }) { return group.cancelAll() }
                // Otherwise the entries of the finished files would wait for Wi-Fi too.
                if hasConfirmedChunk, running[true, default: 0] == 0, publisher.network == .cellular {
                    hasConfirmedChunk = false
                    startCycle()
                }
                if let ended = try await group.next() ?? nil {
                    running[ended, default: 0] -= 1
                } else {
                    needsUploads = false
                    queues = empty
                    group.addTask { await Self.next(of: signals) }
                }
            }
        }
    }

    /// How many operations of one kind may run at once.
    private func limit(_ allowsCellular: Bool, _ running: [Bool: Int]) -> Int {
        let others = running[!allowsCellular, default: 0]
        if !allowsCellular, isRefusedWithoutWiFi || !largeFilesWaitForWiFi { return 0 }
        // A full storage is tried with one chunk, but not with one that may wait for hours.
        if isStorageFull { return allowsCellular || others == 0 ? 1 : 0 }
        let all = configuration.handedOperations
        return allowsCellular ? all - others : max(1, min(all - configuration.reservedOperations, all - others))
    }

    /// Before the first report comes, which would otherwise be lost.
    private func showHanded() async throws {
        let ids = Set(handedChunks.compactMap(\.id))
        var position: Int64 = 0
        while let item = try await store.nextUpload(after: position) {
            if ids.contains(item.id), !publisher.uploading.contains(item.id) { publisher.begin(item) }
            position = item.position
        }
    }

    private static func next(of signals: AsyncStream<Void>) async -> Bool? {
        for await _ in signals { break }
        return nil
    }

    /// Of several files together, so that many small ones are handed over too.
    private func nextChunks(_ queue: inout UploadQueue) async throws -> [Handover.Chunk]? {
        let limit = isStorageFull ? 1 : handoverLimit ?? configuration.handedChunks
        var chunks: [Handover.Chunk] = []
        while chunks.count < limit, let next = try await nextChunk(&queue) {
            chunks.append(Handover.Chunk(next.index, of: next.item.id))
        }
        hold(chunks)
        return chunks.isEmpty ? nil : chunks
    }

    /// From now on nobody else sends these chunks, and a deletion of their files in iCloud waits for them.
    private func hold(_ chunks: [Handover.Chunk]) {
        handedChunks.formUnion(chunks)
        for id in chunks.compactMap(\.id) { chunkStarts(of: id) }
    }

    private func letGo(_ chunks: [Handover.Chunk]) {
        handedChunks.subtract(chunks)
        for id in chunks.compactMap(\.id) { chunkEnds(of: id) }
    }

    /// Throws only what stops all uploads.
    private func deliver(_ delivery: Delivery, by uploads: any BackgroundUploads) async throws -> Bool? {
        let (chunks, patience) = (delivery.rest, Patience(configuration.stallLimit))
        deliveries.append(delivery)
        defer {
            deliveries.removeAll { $0 === delivery }
            letGo(chunks)
            if delivery.isReplaced { (needsUploads, _) = (true, uploadSignal?.yield()) }
        }
        do {
            try await repeated(patience) { try await self.attempt(delivery, patience, by: uploads) }
        } catch CloudError.tooLarge where delivery.rest.count > 1 {
            handoverLimit = delivery.rest.count / 2
            startUploads()
        } catch let error as CloudError where !error.stopsSync {
            // They wait for the next cycle.
            publisher.update { $0.failure = .cloud(code: error.code) }
        }
        return delivery.allowsCellular
    }

    /// Throws `CloudError` when some chunks have to be sent again. The record of an operation is removed only when its end
    /// is known.
    private func attempt(
        _ delivery: Delivery, _ patience: Patience, by uploads: any BackgroundUploads
    ) async throws {
        let ids = Set(delivery.rest.compactMap(\.id))
        for id in ids { publisher.chunkBegins(.up, id) }
        defer { for id in ids { publisher.chunkEnds(.up, id) } }
        while !delivery.rest.isEmpty {
            // The rule may be newer than the delivery.
            if try await !matches(delivery, filesForWiFi(among: ids)) { replace(delivery) }
            if delivery.isReplaced, delivery.handover == nil { return }
            if delivery.waitsForWiFi(publisher.network) { publisher.isOnline() }
            var answer: UploadAnswer?
            if let handover = delivery.handover {
                answer = try await watched(delivery, patience, repeats: Self.repeatedReports) { progress in
                    try await uploads.attach(to: handover.operation, progress: progress)
                }
            } else {
                guard let sent = try await start(delivery, patience, by: uploads) else { return }
                answer = sent
            }
            guard let handover = delivery.handover else { throw CancellationError() }
            var failure: CloudError?
            if let answer, try await currentSuspensions() == handover.suspensions {
                failure = try await take(answer, delivery, ifSuspensionsAre: handover.suspensions)
            } else {
                // Forgotten by the system, or sent before the account or a zone was lost.
                try await confirmFound(delivery)
            }
            // A cancelled operation may have sent more than it says.
            if delivery.isReplaced, answer != nil, !delivery.rest.isEmpty { try await confirmFound(delivery) }
            try await store.removeHandover(handover.operation)
            delivery.handover = nil
            if delivery.isReplaced { return }
            if failure == .offline, delivery.waitsForWiFi(publisher.network) {
                // Nothing would change until there is Wi-Fi. The system has nothing to go on with.
                isRefusedWithoutWiFi = true
                return publisher.update { $0.isHandedOver = false }
            }
            // With a full storage the rest waits for space.
            if !maySend, failure == nil || failure == .storageFull || failure?.stopsSync == false { return }
            if let failure { throw failure }
        }
    }

    /// `nil` when nothing was sent: the files are gone, or the rule about cellular data has changed before the start.
    private func start(
        _ delivery: Delivery, _ patience: Patience, by uploads: any BackgroundUploads
    ) async throws -> UploadAnswer? {
        let suspensions = try await currentSuspensions()
        let files = try await filesToSend(delivery)
        if files.isEmpty { return nil }
        do {
            return try await watched(delivery, patience) { [store] progress in
                try await uploads.send(files, allowsCellular: delivery.allowsCellular) { operation in
                    let handover = Handover(
                        operation: operation, chunks: delivery.rest, suspensions: suspensions,
                        allowsCellular: delivery.allowsCellular)
                    try await store.addHandover(handover)
                    guard delivery.begin(handover) else {
                        try await store.removeHandover(operation)
                        throw CancellationError()
                    }
                    // Not awaited, because the operation starts only after this returns.
                    Task { try? await self.publishHandover() }
                } progress: {
                    progress($0, $1)
                }
            }
        } catch is CancellationError where delivery.isReplaced && delivery.handover == nil {
            try Task.checkCancellation()
            return nil
        }
    }

    /// Reports of the first `repeats` seconds may be old.
    private func watched<Value: Sendable>(
        _ delivery: Delivery, _ patience: Patience, repeats: Double = 0,
        _ operation: @escaping @Sendable (@escaping @Sendable (String, Double) -> Void) async throws -> Value
    ) async throws -> Value {
        let (publisher, now, watch) = (publisher, now, SendingWatch(publisher))
        let (start, wasReplaced) = (now(), delivery.isReplaced)
        let chunks = Dictionary(delivery.rest.map { (Self.name(of: $0), $0) }) { first, _ in first }
        return try await Watchdog(sleep: sleep).run {
            try await operation { name, part in
                guard let chunk = chunks[name], let id = chunk.id, watch.isNew(part, of: name) else { return }
                publisher.setProgress(part, of: chunk.index, in: id)
                let date = now()
                publisher.moved(.up, id, at: date, isNow: date.timeIntervalSince(start) >= repeats)
            }
        } isStuck: {
            // It was cancelled already, but perhaps too early for the system to know it. The next attempt only asks how it
            // ended and has the usual time for that.
            if delivery.isReplaced, !wasReplaced { return true }
            guard !delivery.waitsForWiFi(publisher.network) else {
                watch.rest()
                return false
            }
            return watch.isStuck(limit: patience.limit, at: now())
        }
    }

    private func publishHandover() async throws {
        if try await isAllHandedOver() { publisher.update { $0.isHandedOver = true } }
    }

    /// Whether every chunk that waits is in an operation.
    public func isAllHandedOver() async throws -> Bool {
        guard cloud.backgroundUploads != nil else { return false }
        let handed = Set(try await store.handovers().flatMap(\.chunks))
        var position: Int64 = 0
        while let item = try await store.nextUpload(after: position) {
            guard item.chunks.allSatisfy({ handed.contains(Handover.Chunk($0, of: item.id)) }) else { return false }
            position = item.position
        }
        return !handed.isEmpty
    }

    /// Without chunks of files deleted meanwhile, which are settled.
    private func filesToSend(_ delivery: Delivery) async throws -> [ChunkFile] {
        var files: [ChunkFile] = []
        for chunk in delivery.rest {
            if let file = try await file(of: chunk) {
                files.append(ChunkFile(name: Self.name(of: chunk), file: file))
            } else {
                delivery.settle(chunk)
            }
        }
        return files
    }

    /// `nil` when it was deleted meanwhile, or lost on this device.
    private func file(of chunk: Handover.Chunk) async throws -> URL? {
        guard let id = chunk.id else { return nil }
        do { return try await store.uploadFile(chunk.index, of: id) } catch StorageError.itemNotFound {
        } catch StorageError.contentNotLocal {}
        publisher.end([id])
        return nil
    }

    /// Returns what is wrong with the chunks that are left.
    private func take(
        _ answer: UploadAnswer, _ delivery: Delivery, ifSuspensionsAre suspensions: Int
    ) async throws -> CloudError? {
        var failures: [CloudError] = []
        for chunk in delivery.rest {
            switch answer.results[Self.name(of: chunk)] {
            case .success: try await confirm(chunk, delivery, ifSuspensionsAre: suspensions)
            case .failure(let error): failures.append(error)
            case nil: failures.append(answer.error ?? .refusedWithBatch)
            }
        }
        // Files deleted meanwhile are no failure.
        guard !failures.isEmpty, try await !filesToSend(delivery).isEmpty else { return nil }
        for chunk in delivery.rest {
            if let id = chunk.id { publisher.setProgress(nil, of: chunk.index, in: id) }
        }
        return failures.first(where: \.stopsSync) ?? failures.first { $0 != .refusedWithBatch } ?? failures.first
    }

    /// Asks iCloud which of the chunks it has, before any of them is sent again.
    private func confirmFound(_ delivery: Delivery) async throws {
        let suspensions = try await currentSuspensions()
        let found = try await existing(delivery.rest.map(Self.name).shuffled(), in: .chunks)
        try await checkAnswerCounts()
        for chunk in delivery.rest where found.contains(Self.name(of: chunk)) {
            try await confirm(chunk, delivery, ifSuspensionsAre: suspensions)
        }
    }

    private func confirm(
        _ chunk: Handover.Chunk, _ delivery: Delivery, ifSuspensionsAre suspensions: Int
    ) async throws {
        delivery.settle(chunk)
        guard let id = chunk.id else { return }
        do {
            try await store.confirmChunk(chunk.index, of: id, ifSuspensionsAre: suspensions)
        } catch StorageError.itemNotFound {
            return publisher.end([id])
        }
        // Until the end of the next cycle, which knows more.
        if recordNames[id] != nil { publisher.update { $0.hasFilesToFinish = true } }
        publisher.confirm(chunk.index, of: id)
        // The chunk may have arrived long ago.
        publisher.moved(.up, id, at: now(), isNow: false)
        hasConfirmedChunk = true
        // An operation from before says nothing about the storage now.
        if maySend { setStorageFull(false) }
    }

    private static func name(of chunk: Handover.Chunk) -> String {
        chunk.id.map { chunkName(chunk.index, of: $0) } ?? ""
    }

    // MARK: Deletions and losses

    /// Files with chunks in operations that have not been settled, also in those of the app before it was closed.
    /// Operations that carry only files to be deleted are cancelled.
    func handedFiles(deleting deleted: Set<FileID>) async throws -> Set<FileID> {
        guard let uploads = cloud.backgroundUploads else { return [] }
        var files: Set<FileID> = []
        for handover in try await store.handovers() {
            let ids = Set(handover.chunks.compactMap(\.id))
            files.formUnion(ids)
            if ids.isSubset(of: deleted) { uploads.cancel(handover.operation) }
        }
        return files
    }

    /// What they would send does not belong to the account or to the zones any more. Their records stay, so later iCloud is
    /// asked what it has.
    func cancelHandovers() async {
        guard let uploads = cloud.backgroundUploads else { return }
        for handover in (try? await store.handovers()) ?? [] { uploads.cancel(handover.operation) }
    }
}
