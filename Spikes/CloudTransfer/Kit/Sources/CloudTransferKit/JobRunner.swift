import CryptoKit
import Foundation

public enum JobEvent: Sendable {
    case progress(Job)
    case retrying(what: String, StoreError, delay: TimeInterval)
}

/// Runs a job unit by unit and writes every finished unit to the journal.
///
/// Cancelling the task pauses the job. After a pause, a full storage or a restart of the app, running the job
/// from the journal continues with the units that are not done yet.
public struct JobRunner: Sendable {
    private let store: any CloudStore
    private let journal: JobJournal
    private let retry: RetryPolicy
    private let parallel: Int
    private let keepsFinishedJob: Bool
    private let onEvent: @Sendable (JobEvent) -> Void

    public init(
        store: any CloudStore,
        journal: JobJournal,
        retry: RetryPolicy = RetryPolicy(),
        parallel: Int = 3,
        keepsFinishedJob: Bool = false,
        onEvent: @escaping @Sendable (JobEvent) -> Void = { _ in }
    ) {
        self.store = store
        self.journal = journal
        self.retry = retry
        self.parallel = max(1, parallel)
        self.keepsFinishedJob = keepsFinishedJob
        self.onEvent = onEvent
    }

    /// Returns the finished job and clears the journal, unless the caller first has to save the result. On an error the journal keeps everything done so far.
    public func run(_ start: Job) async throws -> Job {
        var job = start
        job.runs += 1
        try journal.save(job)
        onEvent(.progress(job))

        let retries = RetryCounter(job.retries)
        let clock = ContinuousClock()
        var lastTime = clock.now
        func addTime() {
            let now = clock.now
            job.seconds += (now - lastTime) / .seconds(1)
            lastTime = now
            job.retries = retries.value
        }

        do {
            let pending = (0..<job.unitCount).filter { !job.done.contains($0) }
            try await runUnits(of: job.work, pending: pending, retries: retries) { unit in
                job.done.insert(unit)
                addTime()
                try journal.save(job)
                onEvent(.progress(job))
            }
            if case .upload(let plan) = job.work {
                // Only now may other devices see the file as complete.
                try await retrying("manifest", retries) { try await store.saveManifest(plan) }
            }
        } catch {
            addTime()
            try? journal.save(job)
            onEvent(.progress(job))
            throw error
        }
        addTime()
        if keepsFinishedJob { try journal.save(job) } else { try journal.clear() }
        onEvent(.progress(job))
        return job
    }

    private func runUnits(
        of work: Job.Work, pending: [Int], retries: RetryCounter, onDone: (Int) throws -> Void
    ) async throws {
        var remaining = pending.makeIterator()
        try await withThrowingTaskGroup(of: Int.self) { group in
            func addNext() {
                guard let unit = remaining.next() else { return }
                group.addTask {
                    try await perform(unit, of: work, retries: retries)
                    return unit
                }
            }
            for _ in 0..<parallel { addNext() }
            while let unit = try await group.next() {
                try onDone(unit)
                addNext()
            }
        }
    }

    private func perform(_ unit: Int, of work: Job.Work, retries: RetryCounter) async throws {
        switch work {
        case .upload(let plan):
            let data = plan.chunk(unit)
            try await retrying("chunk \(unit)", retries) {
                try await store.saveChunk(data, name: plan.name(ofChunk: unit))
            }
        case .download(let plan):
            let expected = SHA256.hash(data: plan.chunk(unit))
            try await retrying("chunk \(unit)", retries) {
                let data = try await store.loadChunk(name: plan.name(ofChunk: unit))
                guard SHA256.hash(data: data) == expected else {
                    throw StoreError.damaged("chunk \(unit) does not match its hash")
                }
            }
        case .createCatalog(let plan):
            let batch = plan.batch(unit)
            let records = batch.items.map { plan.record(batch.kind, $0) }
            try await retrying("\(batch.kind.rawValue) \(batch.items)", retries) {
                try await store.saveRecords(records, kind: batch.kind)
            }
        }
    }

    private func retrying(
        _ what: String, _ retries: RetryCounter, _ operation: @Sendable () async throws -> Void
    ) async throws {
        try await retry.run(
            onRetry: {
                retries.add($0)
                onEvent(.retrying(what: what, $0, delay: $1))
            }, operation)
    }
}
