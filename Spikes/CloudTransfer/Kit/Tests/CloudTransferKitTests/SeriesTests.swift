import Foundation
import Synchronization
import Testing

@testable import CloudTransferKit

final class SeriesTests: Sendable {
    private let store = FakeStore()
    private let file = temporaryFile()
    private let set = TestSet(runBytes: 40 * 1024, unit: 1024)
    private let catalog = CatalogPlan(itemCount: 500, thumbnailBytes: 2048)
    private let saved = Collected<Series>()

    private var journal: JobJournal { JobJournal(file: file) }

    deinit { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    private func run(_ series: Series) async throws -> Series {
        var retry = RetryPolicy()
        retry.sleep = { _ in }
        let runner = SeriesRunner(
            store: store, journal: journal, retry: retry, network: { "Wi-Fi" }, onStep: { [saved] in saved.add($0) })
        return try await runner.run(series)
    }

    private func jobs(_ series: Series) -> [Job] {
        series.results.compactMap { if case .transfer(let job) = $0.outcome { job } else { nil } }
    }

    @Test func realTestSetHasTheDocumentedSize() {
        let set = TestSet()
        #expect(set.runs.count == 14)
        #expect(set.runs.reduce(0) { $0 + $1.plan.totalBytes } == 1792 << 20)
        // The second round goes backwards, so a line that slows down does not harm only the last setting.
        #expect(set.runs.prefix(7).map(\.parallel) == set.runs.suffix(7).reversed().map(\.parallel))
        #expect(Set(set.runs.map(\.plan.id)).count == 14)
    }

    @Test func oneDeviceUploadsAndTheOtherMeasuresEverything() async throws {
        let upload = try await run(.upload(set, catalog))
        #expect(upload.isFinished)
        #expect(await store.testSet == set)
        #expect(jobs(upload).count == 15)

        let download = try await run(.download(try #require(await store.testSet), catalog))
        #expect(download.isFinished)
        #expect(jobs(download).map(\.doneBytes) == set.runs.map(\.plan.totalBytes))
        let loads = download.results.compactMap { if case .catalog(let result) = $0.outcome { result } else { nil } }
        #expect(loads.count == 3)
        #expect(loads.allSatisfy { $0.isComplete && $0.parts.count == 2 })
        #expect(saved.values.last == download)
        #expect(try journal.load() == nil)
    }

    @Test func interruptedSeriesContinuesInsideTheUnfinishedRun() async throws {
        // One chunk at a time; with more, those on the way during the interruption are rightly sent again.
        let plan = set.runs[3].plan
        await store.set(failures: [plan.name(ofChunk: 5): [.storageFull("quota")]])
        await #expect(throws: StoreError.storageFull("quota")) { try await run(.upload(set, catalog)) }
        // Other devices must not see an incomplete set.
        #expect(await store.testSet == nil)
        let interrupted = try #require(saved.values.last)
        #expect(interrupted.results.count == 3)
        let before = await store.saves

        let finished = try await run(interrupted)
        #expect(jobs(finished).map(\.runs).prefix(5) == [1, 1, 1, 2, 1])
        // Chunks finished before the interruption are not sent again.
        let after = await store.saves
        #expect(Set(after).count == after.count)
        #expect(after.starts(with: before))
        #expect(await store.testSet == set)
    }

    @Test func transferFinishedJustBeforeTheAppEndedIsNotRepeated() async throws {
        // The app ends after the transfer and before its result is saved.
        let runner = SeriesRunner(
            store: store, journal: journal, network: { "Wi-Fi" },
            onStep: { if $0.results.count == 1 { throw CancellationError() } })
        await #expect(throws: CancellationError.self) { try await runner.run(.upload(set, catalog)) }

        let finished = try await run(.upload(set, catalog))
        let saves = await store.saves
        #expect(Set(saves).count == saves.count)
        #expect(jobs(finished).map(\.runs).prefix(2) == [2, 1])
        #expect(try journal.load() == nil)
    }

    @Test func dataSeenBeforeIsMarkedAsPossiblyCached() {
        let first = Series.download(set, catalog)
        #expect(!first.after([]).filesMayBeCached && !first.after([]).catalogMayBeCached)
        #expect(first.after([first]).filesMayBeCached)
        // A new set has new files, but the catalog is always the same.
        let next = Series.download(TestSet(runBytes: 1024, unit: 1024), catalog).after([first])
        #expect(!next.filesMayBeCached && next.catalogMayBeCached)
        let sync = Series.firstSync(catalog)
        #expect(!sync.after([]).catalogMayBeCached)
        #expect(sync.after([first]).catalogMayBeCached && sync.after([sync]).catalogMayBeCached)
        #expect(!Series.upload(set, catalog).after([first]).catalogMayBeCached)
        #expect(MeasurementReport.text([sync.after([first])]).contains("had the catalog before"))
    }

    @Test func retriesAreCountedByKind() async throws {
        let plan = set.runs[0].plan
        await store.set(failures: [
            plan.name(ofChunk: 0): [.network("a"), .network("a"), .throttled(after: 1, "b"), .temporary("c")],
            "entries": [.throttled(after: nil, "b")],
        ])
        let upload = try await run(.upload(set, catalog))
        #expect(jobs(upload)[0].retries == RetryCount(network: 2, throttled: 1, other: 1))
        #expect(jobs(upload)[14].retries == RetryCount(throttled: 1))

        await store.set(failures: ["thumbnails": [.network("a")]])
        let sync = try await run(.firstSync(catalog))
        guard case .catalog(let first) = sync.results[0].outcome else { throw StoreError.missing("catalog") }
        #expect(first.retries == RetryCount(network: 1))
    }

    @Test func reportShowsNumbersAndNoErrorTexts() async throws {
        await store.set(failures: [set.runs[0].plan.name(ofChunk: 0): [.temporary("iCloud.secret.container")]])
        var upload = try await run(.upload(set, catalog))
        upload.device = "Mac16,1, macOS 27.3"
        let download = Series.download(set, catalog).after([upload])
        let report = MeasurementReport.text([upload, download])
        #expect(report.contains("## Upload: Mac16,1, macOS 27.3"))
        #expect(report.contains("finished, 16 of 16 steps"))
        #expect(report.contains("NOT FINISHED, 0 of 17 steps"))
        #expect(report.contains("had the files before"))
        #expect(!report.contains("secret"))
        #expect(!report.contains(set.runs[0].plan.id))
    }

    @Test func reportRowsAreCalculatedFromTheJob() {
        var job = Job(.download(TransferPlan(totalBytes: 128 << 20, chunkSize: 4 << 20)))
        job.done = Set(0..<32)
        job.seconds = 16
        job.runs = 2
        job.retries = RetryCount(network: 1)
        let row = MeasurementReport.row(StepResult(outcome: .transfer(job), parallel: 4, network: "Wi-Fi"))
        #expect(row == "| 4 MiB | 4 | 128 | 16.0 | 8.00 | 2.00 | 1/0/0 | 2 | Wi-Fi |")
    }

    @Test func seriesSurvivesARestart() async throws {
        let series = try await run(.firstSync(CatalogPlan(itemCount: 0)))
        let decoded = try JSONDecoder().decode(Series.self, from: JSONEncoder().encode(series))
        #expect(decoded == series)
    }
}
