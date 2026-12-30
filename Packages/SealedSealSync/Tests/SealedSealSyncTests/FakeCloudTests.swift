import Foundation
import SealedSealFakeCloud
import SealedSealStorage
import SealedSealSync
import Synchronization
import Testing

private func record(_ name: String, _ byte: UInt8 = 1, size: Int = 600, content: Int? = 1) -> CloudRecord {
    CloudRecord(name: name, sealed: Data(repeating: byte, count: size), content: content)
}

extension CloudDatabase {
    /// All pages joined into one.
    fileprivate func allChanges(in zone: CloudZone = .catalog, since token: Data? = nil) async throws -> CloudPage {
        var all = try await changes(in: zone, since: token)
        while all.hasMore {
            let page = try await changes(in: zone, since: all.token)
            all.records += page.records
            all.deletedNames += page.deletedNames
            (all.token, all.hasMore) = (page.token, page.hasMore)
        }
        return all
    }

    /// Saves a chunk through a temporary file, which exists until the end of the call.
    fileprivate func saveChunk(
        _ data: Data, name: String, progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "SealedSealSyncTests-\(UUID().uuidString)")
        try data.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try await saveChunk(file, name: name, progress: progress)
    }

    @discardableResult
    fileprivate func save(_ records: [CloudRecord]) async throws -> [String: Result<Data, CloudError>] {
        try await save(records, in: .catalog, policy: .ifServerRecordUnchanged)
    }
}

struct FakeCloudTests {
    private let cloud = FakeCloud()

    private func twoDevices() async throws -> (FakeDevice, FakeDevice) {
        let (first, second) = (await cloud.device(), await cloud.device())
        try await first.createZones(Set(CloudZone.allCases))
        return (first, second)
    }

    // MARK: Saving

    @Test func oldVersionIsRefusedWithServerRecord() async throws {
        let (first, second) = try await twoDevices()
        try await first.save([record("a", 1)])
        var old = try #require(try await second.allChanges().records.first)
        var new = old
        new.sealed = Data([2])
        let fields = try #require(try await first.save([new])["a"]).get()

        old.sealed = Data([3])
        let results = try await second.save([old, record("b")])
        new.systemFields = fields
        #expect(results == ["a": .failure(.conflict(new)), "b": .failure(.refusedWithBatch)])
        #expect(await cloud.records(in: .catalog) == ["a": new])

        // Based on the record of the server, the save passes.
        old.systemFields = fields
        #expect(try await second.save([old, record("b")]).values.allSatisfy { (try? $0.get()) != nil })
    }

    @Test func newRecordDoesNotReplaceExisting() async throws {
        let (first, second) = try await twoDevices()
        try await first.save([record("a", 1)])
        let existing = try #require(await cloud.records(in: .catalog)["a"])
        #expect(try await second.save([record("a", 2)]) == ["a": .failure(.conflict(existing))])
        // Thumbnails are saved without comparing.
        for byte in [1, 2] as [UInt8] {
            let results = try await second.save([record("t", byte)], in: .thumbnails, policy: .allKeys)
            #expect(throws: Never.self) { try results["t"]?.get() }
        }
        #expect(await cloud.records(in: .thumbnails)["t"]?.sealed.first == 2)
    }

    @Test func changeOfDeletedRecordIsNotFound() async throws {
        let (first, second) = try await twoDevices()
        try await first.save([record("a")])
        let known = try await second.allChanges().records
        try await first.delete(["a", "never existed"], in: .catalog)
        #expect(try await second.save(known) == ["a": .failure(.notFound)])
    }

    @Test func lostResponseStoresRecord() async throws {
        let (first, second) = try await twoDevices()
        await cloud.fail(.afterStoring(.offline), at: await cloud.calls.count + 1)
        await #expect(throws: CloudError.offline) { try await first.save([record("a")]) }
        #expect(try await second.allChanges().records.map(\.name) == ["a"])

        await cloud.fail(.before(.offline), at: await cloud.calls.count + 1)
        await #expect(throws: CloudError.offline) { try await first.save([record("b")]) }
        #expect(try await second.allChanges().records.map(\.name) == ["a"])
        // Only the chosen call fails.
        try await first.save([record("b")])
    }

    @Test func oneRefusedRecordStopsBatch() async throws {
        let (first, _) = try await twoDevices()
        await cloud.fail(.refusing("b", .other(code: 15)), at: await cloud.calls.count + 1)
        let results = try await first.save([record("a"), record("b")])
        #expect(results == ["a": .failure(.refusedWithBatch), "b": .failure(.other(code: 15))])
        #expect(await cloud.records(in: .catalog).isEmpty)
    }

    @Test func tooLargeRequestIsRefusedWhole() async throws {
        let (first, _) = try await twoDevices()
        await cloud.setLimits(recordsPerRequest: 50, bytesPerRequest: 100_000)
        let many = (0..<51).map { record("\($0)") }
        await #expect(throws: CloudError.tooLarge) { try await first.save(many) }
        await #expect(throws: CloudError.tooLarge) { try await first.save([record("large", size: 100_001)]) }
        await #expect(throws: CloudError.tooLarge) { try await first.delete(many.map(\.name), in: .catalog) }
        await #expect(throws: CloudError.tooLarge) { try await first.existing(many.map(\.name), in: .catalog) }
        #expect(await cloud.records(in: .catalog).isEmpty)
        try await first.save(Array(many.prefix(50)))
        #expect(await cloud.records(in: .catalog).count == 50)
    }

    @Test func fullStorageRefusesOnlySaves() async throws {
        let (first, second) = try await twoDevices()
        let chunk = Data(repeating: 7, count: 4_000)
        try await first.saveChunk(chunk, name: "f-0")
        try await first.save([record("a")])
        await cloud.setQuota(4_700)

        await #expect(throws: CloudError.storageFull) { try await first.save([record("b")]) }
        await #expect(throws: CloudError.storageFull) { try await first.saveChunk(chunk, name: "f-1") }
        #expect(await cloud.usedBytes() == 4_600)

        // Reading, repeating a chunk and a smaller version of an entry need no more space.
        var smaller = try #require(try await second.allChanges().records.first)
        smaller.sealed = Data([1])
        await #expect(throws: Never.self) { try await second.loadChunk("f-0") { _ in } }
        try await first.saveChunk(chunk, name: "f-0")
        await #expect(throws: Never.self) { try await first.save([smaller])["a"]?.get() }

        try await first.delete(["f-0"], in: .chunks)
        try await first.saveChunk(chunk, name: "f-1")
        #expect(await cloud.usedBytes() == 4_001)
    }

    // MARK: Changes

    @Test func largeCatalogComesInPages() async throws {
        let (first, second) = try await twoDevices()
        let names = (0..<10_000).map { String(format: "%05d", $0) }
        for start in stride(from: 0, to: names.count, by: 400) {
            try await first.save(names[start..<start + 400].map { record($0) })
        }
        let all = try await second.allChanges()
        #expect(all.records.map(\.name) == names)
        #expect(await cloud.calls.filter { $0.operation == .changes }.count == 25)
        let nothing = try await second.allChanges(since: all.token)
        #expect(nothing.records.isEmpty && nothing.deletedNames.isEmpty)
    }

    @Test func changesDuringFetchAreNotMissed() async throws {
        let (first, second) = try await twoDevices()
        await cloud.setLimits(recordsPerPage: 2)
        try await first.save(["a", "b", "c", "d", "e"].map { record($0) })
        let page = try await second.changes(in: .catalog, since: nil)
        #expect(page.records.map(\.name) == ["a", "b"])
        #expect(page.hasMore)

        var changed = page.records[0]
        changed.sealed = Data([9])
        try await first.save([changed])
        try await first.delete(["b", "d"], in: .catalog)
        let rest = try await second.allChanges(since: page.token)
        #expect(rest.records.map(\.name) == ["c", "e", "a"])
        #expect(rest.records.last?.sealed == Data([9]))
        #expect(rest.deletedNames == ["b", "d"])
    }

    @Test func expiredTokenHidesDeletions() async throws {
        let (first, second) = try await twoDevices()
        try await first.save([record("a"), record("b")])
        let token = try await second.allChanges().token
        try await first.delete(["a"], in: .catalog)
        #expect(try await second.allChanges(since: token).deletedNames == ["a"])

        await cloud.expireTokens()
        await #expect(throws: CloudError.tokenExpired) { try await second.changes(in: .catalog, since: token) }
        let all = try await second.allChanges()
        #expect(all.records.map(\.name) == ["b"])
        #expect(all.deletedNames.isEmpty)
        #expect(try await second.allChanges(since: all.token).deletedNames.isEmpty)
    }

    // MARK: Chunks

    @Test func chunkTravelsBetweenDevices() async throws {
        let (first, second) = try await twoDevices()
        let data = Data((0..<4 * 1024 * 1024).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let progress = Mutex<[Double]>([])
        try await first.saveChunk(data, name: "f-0") { value in
            progress.withLock { $0.append(value) }
        }
        #expect(progress.withLock { $0 } == [0.5, 1])

        let loaded = try await second.loadChunk("f-0") { _ in }
        #expect(try Data(contentsOf: loaded) == data)
        // The receiver may move the file away, the next load makes a new one.
        try FileManager.default.removeItem(at: loaded)
        #expect(try Data(contentsOf: try await second.loadChunk("f-0") { _ in }) == data)

        await #expect(throws: CloudError.notFound) { try await second.loadChunk("f-1") { _ in } }
        #expect(try await second.existing(["f-0", "f-1"], in: .chunks) == ["f-0"])
    }

    @Test func lostResponseOfChunkComesAfterFullProgress() async throws {
        let (first, second) = try await twoDevices()
        let progress = Mutex<[Double]>([])
        await cloud.fail(.afterStoring(.offline), at: await cloud.calls.count + 1)
        await #expect(throws: CloudError.offline) {
            try await first.saveChunk(Data([1]), name: "f-0") { value in
                progress.withLock { $0.append(value) }
            }
        }
        #expect(progress.withLock { $0.last } == 1)
        #expect(try await second.existing(["f-0"], in: .chunks) == ["f-0"])
    }

    // MARK: Accounts and zones

    @Test func anotherAccountHasItsOwnData() async throws {
        let (first, second) = try await twoDevices()
        try await first.save([record("a")])
        let original = try await second.accountID()
        let zones = try await second.zoneIDs()

        second.signIn(to: "other")
        #expect(try await second.accountID() != original)
        #expect(try await second.zoneIDs().isEmpty)
        await #expect(throws: CloudError.zoneMissing) { try await second.changes(in: .catalog, since: nil) }

        second.signIn(to: nil)
        await #expect(throws: CloudError.notSignedIn) { try await second.accountID() }
        await #expect(throws: CloudError.notSignedIn) { try await second.zoneIDs() }

        second.signIn(to: original)
        #expect(try await second.zoneIDs() == zones)
        #expect(try await second.allChanges().records.count == 1)
    }

    @Test func offlineDeviceDoesNotStopOthers() async throws {
        let (first, second) = try await twoDevices()
        second.setOffline(true)
        await #expect(throws: CloudError.offline) { try await second.accountID() }
        await #expect(throws: CloudError.offline) { try await second.allChanges() }
        try await first.save([record("a")])
        second.setOffline(false)
        #expect(try await second.allChanges().records.count == 1)
    }

    @Test func secondDeviceTakesZonesOfFirst() async throws {
        let (first, second) = try await twoDevices()
        let zones = try await first.zoneIDs()
        #expect(Set(zones.keys) == Set(CloudZone.allCases))
        #expect(zones.values.allSatisfy { $0.count == 16 })
        try await second.createZones(Set(CloudZone.allCases))
        #expect(try await second.zoneIDs() == zones)
    }

    @Test(arguments: CloudZone.allCases) func lostZoneComesBackAsAnother(_ zone: CloudZone) async throws {
        let (first, second) = try await twoDevices()
        let zones = try await first.zoneIDs()
        await cloud.removeZone(zone)
        #expect(try await second.zoneIDs() == zones.filter { $0.key != zone })
        await #expect(throws: CloudError.zoneMissing) { try await second.existing(["a"], in: zone) }

        try await second.createZones([zone])
        let new = try await first.zoneIDs()
        #expect(new[zone] != nil && new[zone] != zones[zone])
        #expect(new.filter { $0.key != zone } == zones.filter { $0.key != zone })
    }

    @Test func tokenOfLostZoneIsNotValidInNewOne() async throws {
        let (first, second) = try await twoDevices()
        try await first.save([record("a")])
        let token = try await second.allChanges().token
        await cloud.removeZone(.catalog)
        try await first.createZones([.catalog])
        await #expect(throws: CloudError.tokenExpired) { try await second.changes(in: .catalog, since: token) }
        #expect(try await second.allChanges().records.isEmpty)
    }

    @Test func removedDataAreGoneForAllDevices() async throws {
        let (first, second) = try await twoDevices()
        try await first.save([record("a")])
        await cloud.removeAllData()
        #expect(try await first.zoneIDs().isEmpty)
        #expect(await cloud.usedBytes() == 0)
        await #expect(throws: CloudError.zoneDeletedByUser) { try await second.changes(in: .catalog, since: nil) }
        await #expect(throws: CloudError.zoneDeletedByUser) { try await first.save([record("a")]) }
        try await first.createZones(Set(CloudZone.allCases))
        #expect(try await second.allChanges().records.isEmpty)
    }

    // MARK: Control by the test

    @Test func callsAreWrittenDownAndCanBeHeld() async throws {
        let (first, second) = try await twoDevices()
        let before = await cloud.calls.count
        let seen = Mutex<[Int]>([])
        let cloud = cloud
        await cloud.setBeforeCall { call in
            // The state of the cloud can be read before each call takes effect.
            let count = await cloud.records(in: .catalog).count
            seen.withLock { $0.append(count) }
            if call.operation == .changes { _ = try? await first.save([record("b")]) }
        }
        try await first.save([record("a")])
        #expect(try await second.allChanges().records.map(\.name) == ["a", "b"])
        #expect(seen.withLock { $0 } == [0, 1, 1])
        let calls = await cloud.calls.dropFirst(before)
        #expect(calls.map(\.operation) == [.save, .changes, .save])
        #expect(calls.map(\.names) == [["a"], [], ["b"]])
        #expect(calls.map(\.number) == [before + 1, before + 2, before + 3])
    }

    @Test func cancelledCallStoresNothing() async throws {
        let (first, _) = try await twoDevices()
        let cloud = cloud
        await cloud.setBeforeCall { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let task = Task { try await first.save([record("a")]) }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await cloud.records(in: .catalog).isEmpty)
    }
}
