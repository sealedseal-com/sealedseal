import Foundation
import Testing

@testable import CloudTransferKit

final class JobRunnerTests: Sendable {
    private let store = FakeStore()
    private let plan = TransferPlan(totalBytes: 20 * 1024 - 5, chunkSize: 1024)
    private let file = temporaryFile()
    private let delays = Collected<TimeInterval>()
    private let retries = Collected<String>()

    private var journal: JobJournal { JobJournal(file: file) }

    deinit { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    /// Every call makes a new runner, as after a restart of the app.
    private func run(_ job: Job, parallel: Int = 1) async throws -> Job {
        var retry = RetryPolicy()
        retry.sleep = { [delays] in delays.add($0) }
        let runner = JobRunner(store: store, journal: journal, retry: retry, parallel: parallel) { [retries] event in
            if case .retrying(let what, _, _) = event { retries.add(what) }
        }
        return try await runner.run(job)
    }

    private func resume() async throws -> Job { try await run(#require(try journal.load())) }

    @Test(arguments: [1, 4])
    func uploadsAndDownloadsEverything(parallel: Int) async throws {
        let uploaded = try await run(Job(.upload(plan)), parallel: parallel)
        #expect(uploaded.doneBytes == plan.totalBytes)
        #expect(await store.chunks.count == 20)
        #expect(await store.manifest == plan)
        #expect(try journal.load() == nil)

        let downloaded = try await run(Job(.download(plan)), parallel: parallel)
        #expect(downloaded.doneBytes == plan.totalBytes)
        #expect(await Set(store.loads).count == 20)
    }

    /// The default chunk size of the spike, to check memory and speed with real amounts of data.
    @Test func transfersRealisticChunks() async throws {
        let plan = TransferPlan(totalBytes: 50 << 20, chunkSize: 4 << 20)
        _ = try await run(Job(.upload(plan)), parallel: 3)
        let job = try await run(Job(.download(plan)), parallel: 3)
        #expect(job.doneBytes == 50 << 20)
        #expect(job.bytesPerSecond > 0)
    }

    @Test func pauseAndRestartContinueWithoutRepeatedWork() async throws {
        // The upload waits for the hook, otherwise it could pass the seventh save before the hook is set.
        let (gate, opener) = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            for await _ in gate { break }
            return try await run(Job(.upload(plan)))
        }
        await store.set(onSave: { if $0 == 7 { task.cancel() } })
        opener.yield()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await store.manifest == nil)
        let saved = try #require(try journal.load())
        #expect(saved.done == Set(0..<7))

        await store.set(onSave: nil)
        let finished = try await resume()
        #expect(finished.runs == 2)
        #expect(await store.saves.count == 20)
        #expect(await store.manifest == plan)
    }

    @Test func workLostFromTheJournalIsRepeatedSafely() async throws {
        // The app was killed after the save reached the server and before the journal was written.
        try await store.saveChunk(plan.chunk(0), name: plan.name(ofChunk: 0))
        _ = try await run(Job(.upload(plan)))
        #expect(await store.chunks.count == 20)
        _ = try await run(Job(.download(plan)))
    }

    @Test func longNetworkOutageIsWaitedOut() async throws {
        let outage = [StoreError](repeating: .network("offline"), count: 30)
        await store.set(failures: [plan.name(ofChunk: 3): outage])
        _ = try await run(Job(.upload(plan)))
        #expect(delays.values.count == 30)
        #expect(Array(delays.values.prefix(6)) == [1, 2, 4, 8, 15, 15])
        #expect(retries.values.allSatisfy { $0 == "chunk 3" })
    }

    @Test func throttlingWaitsAsLongAsTheServerAsks() async throws {
        await store.set(failures: [plan.name(ofChunk: 0): [.throttled(after: 40, ""), .throttled(after: nil, "")]])
        _ = try await run(Job(.upload(plan)))
        #expect(delays.values == [40, 2])
    }

    @Test func fullStoragePausesAndNothingIsLost() async throws {
        await store.set(capacity: 12)
        await #expect(throws: StoreError.storageFull("quota")) { try await run(Job(.upload(plan))) }
        #expect(delays.values.isEmpty)
        #expect(await store.manifest == nil)
        #expect(try journal.load()?.done.count == 12)

        // Still full after the restart, then the user frees some space.
        await #expect(throws: StoreError.storageFull("quota")) { try await resume() }
        await store.set(capacity: .max)
        _ = try await resume()
        #expect(await store.manifest == plan)
        _ = try await run(Job(.download(plan)))
    }

    @Test func fullStorageAtTheManifestResumesAtTheManifest() async throws {
        await store.set(failures: ["manifest": [.storageFull("quota")]])
        await #expect(throws: StoreError.storageFull("quota")) { try await run(Job(.upload(plan))) }
        _ = try await resume()
        #expect(await store.saves.count == 20)
        #expect(await store.manifest == plan)
    }

    @Test func unclearErrorsAreRetriedALimitedNumberOfTimes() async throws {
        let name = plan.name(ofChunk: 2)
        await store.set(failures: [name: [StoreError](repeating: .temporary("?"), count: 4)])
        _ = try await run(Job(.upload(plan)))
        await store.set(failures: [name: [StoreError](repeating: .temporary("?"), count: 5)])
        await #expect(throws: StoreError.temporary("?")) { try await run(Job(.upload(plan))) }
    }

    @Test func damagedAndMissingChunksStopTheDownload() async throws {
        _ = try await run(Job(.upload(plan)))
        await store.damage(plan.name(ofChunk: 5))
        await #expect(throws: StoreError.damaged("chunk 5 does not match its hash")) {
            try await run(Job(.download(plan)))
        }
        #expect(try journal.load()?.done == Set(0..<5))
        await store.remove(plan.name(ofChunk: 5))
        await #expect(throws: StoreError.missing(plan.name(ofChunk: 5))) { try await resume() }
    }

    @Test func catalogOfTenThousandItemsIsCreatedAndLoaded() async throws {
        let catalog = CatalogPlan(thumbnailBytes: 2048)
        await store.set(failures: ["thumbnails": [.throttled(after: 3, "")]])
        let job = try await run(Job(.createCatalog(catalog)), parallel: 3)
        #expect(job.doneBytes == 10_000 * (600 + 2048))

        let loader = CatalogLoader(store: store)
        let entries = try await loader.load(catalog, withThumbnails: false)
        #expect(entries.isComplete)
        #expect(entries.parts.map(\.pages) == [25])
        let all = try await loader.load(catalog, withThumbnails: true)
        #expect(all.isComplete)
        #expect(all.parts.map(\.kind) == [.entries, .thumbnails])
        #expect(all.parts[1].seconds >= all.parts[0].seconds)
    }

    @Test func repeatedCatalogBatchReplacesItsRecords() async throws {
        // The app was killed after the batch reached the server and before the journal was written.
        let catalog = CatalogPlan(itemCount: 500)
        let batch = catalog.batch(0)
        try await store.saveRecords(batch.items.map { catalog.record(batch.kind, $0) }, kind: batch.kind)
        _ = try await run(Job(.createCatalog(catalog)))
        #expect(await store.records[.entries]?.count == 500)
        #expect(try await CatalogLoader(store: store).load(catalog, withThumbnails: true).isComplete)
    }

    @Test func incompleteCatalogIsReported() async throws {
        let catalog = CatalogPlan(itemCount: 500)
        _ = try await run(Job(.createCatalog(catalog)))
        await store.replaceRecord(.entries, at: 3, with: SmallRecord(name: "item-3", data: Data([1])))
        let result = try await CatalogLoader(store: store).load(catalog, withThumbnails: true)
        #expect(!result.isComplete)
        #expect(result.parts[0].complete == 499)
        #expect(result.parts[0].damaged == 1)
        #expect(result.parts[1].complete == 500)
    }
}
