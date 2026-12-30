import Foundation
import Testing

@testable import CloudTransferKit

struct PlanTests {
    @Test func chunksCoverTheWholeFile() {
        let plan = TransferPlan(totalBytes: 10 * 1024 + 3, chunkSize: 1024)
        #expect(plan.chunkCount == 11)
        #expect((0..<plan.chunkCount).map { plan.chunk($0).count }.reduce(0, +) == plan.totalBytes)
        #expect(plan.chunk(10).count == 3)
        #expect(TransferPlan(totalBytes: 2048, chunkSize: 1024).chunkCount == 2)
    }

    @Test func fiveGigabytesInDefaultChunks() {
        let plan = TransferPlan(totalBytes: 5 << 30, chunkSize: 4 << 20)
        #expect(plan.chunkCount == 1280)
        #expect(Job(.upload(plan)).totalBytes == 5 << 30)
    }

    @Test func madeUpDataIsRepeatableAndDiffers() {
        let data = MadeUpData.bytes(count: 4096, seed: 1, stream: 1)
        #expect(data == MadeUpData.bytes(count: 4096, seed: 1, stream: 1))
        #expect(data != MadeUpData.bytes(count: 4096, seed: 2, stream: 1))
        #expect(data.prefix(1001) == MadeUpData.bytes(count: 1001, seed: 1, stream: 1))
        // Neighboring streams must not be shifted copies of each other.
        #expect(MadeUpData.bytes(count: 4096, seed: 1, stream: 2).range(of: data.suffix(8)) == nil)
        #expect(data.range(of: MadeUpData.bytes(count: 8, seed: 1, stream: 2)) == nil)
    }

    @Test func madeUpDataCannotBeCompressed() throws {
        let data = MadeUpData.bytes(count: 1 << 20, seed: 7, stream: 0)
        #expect(try (data as NSData).compressed(using: .lzfse).length > data.count * 99 / 100)
    }

    @Test func catalogBatchesCoverEveryRecordWithinLimits() {
        let plan = CatalogPlan()
        for kind in RecordKind.allCases {
            let batches = (0..<plan.batchCount).map(plan.batch).filter { $0.kind == kind }
            #expect(batches.flatMap { Array($0.items) } == Array(0..<10_000))
            #expect(batches.allSatisfy { $0.items.count <= 400 })
            #expect(batches.allSatisfy { $0.items.count * plan.bytes(of: kind) < 2_000_000 })
        }
    }

    @Test func journalKeepsAJob() throws {
        let file = temporaryFile()
        let journal = JobJournal(file: file)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        #expect(try journal.load() == nil)
        var job = Job(.upload(TransferPlan(totalBytes: 100, chunkSize: 10)))
        job.done = [1, 5]
        job.seconds = 2.5
        try journal.save(job)
        #expect(try journal.load() == job)
        try journal.clear()
        #expect(try journal.load() == nil)
    }
}

func temporaryFile() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "CloudTransferKit-\(UUID().uuidString)/job.json")
}
