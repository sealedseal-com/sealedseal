import Foundation
import SealedSealCore
import SealedSealFakeCloud
import Synchronization
import Testing

@testable import SealedSealStorage
@testable import SealedSealSync

/// How far another device is with an upload (#245). The time passes only when the test says so.
@Suite(.timeLimit(.minutes(1))) struct ElsewhereTests {
    /// What iCloud lets the Mac send.
    private final class Gate: Sendable {
        struct State {
            var chunks: Int
            /// The first entry, without the content, is there.
            var isAnnounced = false
            /// The entry of the whole file may go.
            var entry = false
        }

        private let state: Mutex<State>

        init(chunks: Int = 0) { state = Mutex(State(chunks: chunks)) }

        func change(_ body: (inout State) -> Void) { state.withLock { body(&$0) } }

        func isOpen(for call: FakeCloud.Call) -> Bool {
            state.withLock { state in
                switch call.operation {
                case .saveChunk: Int(call.names[0].split(separator: "-")[1]).map { $0 < state.chunks } ?? true
                case .save where call.zone == .catalog: state.entry || !state.isAnnounced
                default: true
                }
            }
        }
    }

    private struct Upload {
        let mac: Device
        let phone: Device
        let file: FileID
    }

    private static let interval = SyncConfiguration().elsewhereInterval
    private let vaults: TestVaults
    private let cloud = FakeCloud()
    private let time = ManualTime()
    private let clock = TestClock()

    init() throws { vaults = try TestVaults() }

    private func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
        let end = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < end {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return false
    }

    /// Waits until a round has ended, and for the cycle it may have started.
    private func roundEnds(_ phone: Device, next: Double = interval) async {
        #expect(await eventually { time.waits.contains(next) }, "\(time.waits)")
        await phone.engine.waitUntilIdle()
    }

    private func nextRound(_ phone: Device, after wait: Double = interval, next: Double = interval) async {
        await roundEnds(phone, next: wait)
        clock.advance(by: wait)
        time.advance(by: wait)
        await roundEnds(phone, next: next)
    }

    /// The questions about chunks. Only the phone asks in these tests while they are counted.
    private func questions() async -> [[String]] {
        await cloud.calls.filter { $0.operation == .existing && $0.zone == .chunks }.map(\.names)
    }

    private func loads() async -> Int { await cloud.calls.filter { $0.operation == .loadChunk }.count }

    private func percent(_ file: FileID, on phone: Device) async throws -> Int? {
        let state = try await phone.state
        let status = try await phone.vault.status(
            of: file, moving: state.movingElsewhere, elsewhere: state.uploadsElsewhere)
        #expect(status.isMoving == state.movingElsewhere.contains(file))
        if case .uploadingElsewhere(let percent) = status.state { return percent }
        return nil
    }

    /// A Mac that is uploading a file of ten chunks as far as the gate allows, and a phone that knows about it.
    private func startUpload(_ gate: Gate) async throws -> Upload {
        await cloud.setBeforeCall { call in
            while !gate.isOpen(for: call), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        }
        let mac = try await Device("Mac", vaults, cloud)
        let file = try await mac.importFile("a.mov", chunks: 10, vaults).id
        await mac.engine.syncNow()
        gate.change { $0.isAnnounced = true }
        let phone = try await Device("phone", vaults, cloud, clock: clock, time: time)
        await phone.sync()
        return Upload(mac: mac, phone: phone, file: file)
    }

    private func open(_ gate: Gate, _ chunks: Int) async {
        gate.change { $0.chunks = chunks }
        #expect(await eventually { await cloud.names(in: .chunks).count == chunks })
    }

    /// Files another device has only announced. Returns their identifiers.
    private func announce(_ count: Int, chunks: Int, by device: Device) async throws -> [FileID] {
        var ids: [FileID] = []
        var records: [CloudRecord] = []
        for number in 0..<count {
            let entry = CatalogEntry(
                id: FileID(), parentID: nil, name: "\(number).mov", kind: .video,
                layout: ChunkLayout(
                    chunkSize: TestVaults.chunkSize, plaintextLength: Int64(chunks * TestVaults.chunkSize)),
                createdAt: Date(), modifiedAt: Date())
            let name = VaultStore.newRecordName()
            let sealed = try CatalogCipher(vaultKey: vaults.key).seal(entry, recordName: name)
            records.append(CloudRecord(name: name, sealed: sealed, content: 0))
            ids.append(entry.id)
        }
        for result in try await device.cloud.save(records, in: .catalog, policy: .allKeys).values {
            _ = try result.get()
        }
        return ids
    }

    // MARK: The number

    /// From the first chunk to the content on the phone. What was found must change nothing before the entry comes.
    @Test func uploadIsShownUntilItsEntryComes() async throws {
        let gate = Gate()
        let upload = try await startUpload(gate)
        let (mac, phone) = (upload.mac, upload.phone)
        let file = upload.file
        try await phone.vault.setMode(.alwaysOffline, of: file)
        await phone.engine.setShown([file])
        await roundEnds(phone)
        #expect(try await percent(file, on: phone) == nil)

        for (chunks, expected) in [(3, 30), (5, 50), (10, 99)] {
            await open(gate, chunks)
            await nextRound(phone)
            #expect(try await percent(file, on: phone) == expected)
            #expect(try await phone.state.movingElsewhere == [file])
        }
        #expect(await loads() == 0)
        #expect(try await phone.vault.contentsToCheck().isEmpty)
        #expect(try await phone.vault.status(of: file).state == .notUploadedYet)
        let state = try await phone.state
        #expect(state.waitingBytes == 0 && state.progress.isEmpty)

        gate.change { $0.entry = true }
        await mac.engine.waitUntilIdle()
        #expect(await cloud.contents().values.first == 1)
        // Nobody tells the phone, and its regular cycle is far away.
        for _ in 0..<4 where await loads() == 0 { await nextRoundOrEnd(phone) }
        #expect(await loads() == 10)
        #expect(try await phone.vault.status(of: file).state == .onDevice)
        await nextRoundOrEnd(phone)
        #expect(try await phone.isSettled)
        for device in [mac, phone] { await device.close() }
    }

    /// When the file is complete there is no other round.
    private func nextRoundOrEnd(_ phone: Device) async {
        clock.advance(by: Self.interval)
        time.advance(by: Self.interval)
        let isOver = { try await phone.state.uploadsElsewhere.isEmpty }
        _ = await eventually { (try? await isOver()) == true || time.waits.contains(Self.interval) }
        await phone.engine.waitUntilIdle()
    }

    @Test func iconStandsWhenNumberDoes() async throws {
        let gate = Gate(chunks: 2)
        let upload = try await startUpload(gate)
        let (mac, phone) = (upload.mac, upload.phone)
        let file = upload.file
        #expect(await eventually { await cloud.names(in: .chunks).count == 2 })
        await phone.engine.setShown([file])
        await roundEnds(phone)
        // Nobody knows when these came.
        #expect(try await percent(file, on: phone) == 20)
        #expect(try await phone.state.movingElsewhere.isEmpty)
        await open(gate, 4)
        await nextRound(phone)
        #expect(try await phone.state.movingElsewhere == [file])
        for _ in 0..<8 { await nextRound(phone) }
        #expect(try await phone.state.movingElsewhere == [file])
        await nextRound(phone)
        #expect(try await phone.state.movingElsewhere.isEmpty)
        #expect(try await percent(file, on: phone) == 40)

        // A chunk that was found is never asked for again.
        let asked = await questions().flatMap(\.self)
        #expect(asked.filter { $0.hasSuffix("-0") }.count == 1)
        #expect(asked.filter { $0.hasSuffix("-9") }.count > 9)
        // Unless the confirmations no longer hold, because then it may be another iCloud.
        try await phone.store.suspendConfirmations()
        await nextRound(phone)
        #expect(await questions().last?.count == 10)
        for device in [mac, phone] { await device.close() }
    }

    /// The other device was closed before it sent the entry. The phone looks for it less and less.
    @Test func entryThatNeverComes() async throws {
        let gate = Gate(chunks: 10)
        let upload = try await startUpload(gate)
        let (mac, phone) = (upload.mac, upload.phone)
        let file = upload.file
        #expect(await eventually { await cloud.names(in: .chunks).count == 10 })
        func cycles() async -> Int {
            await cloud.calls.filter { $0.operation == .changes && $0.zone == .catalog }.count
        }
        #expect(await eventually { await questions().count == 1 })
        let before = await cycles()
        await phone.engine.setShown([file])
        await roundEnds(phone)
        for _ in 0..<40 { await nextRound(phone) }
        // At once and after 1, 2, 4, 8 and 16 more rounds.
        #expect(await cycles() - before == 6)
        #expect(await questions().count == 2)
        #expect(try await percent(file, on: phone) == 99)
        #expect(await loads() == 0)
        for device in [mac, phone] { await device.close() }
    }

    // MARK: How much is asked

    @Test func manyFilesShareTheLimit() async throws {
        let phone = try await Device("phone", vaults, cloud, clock: clock, time: time)
        await phone.sync()
        let small = try await announce(300, chunks: 2, by: phone)
        let large = try await announce(1, chunks: 500, by: phone)
        await phone.sync()
        await phone.engine.setShown(Set(small + large))
        await roundEnds(phone)
        for _ in 0..<3 { await nextRound(phone) }
        let questions = await questions()
        #expect(questions.map(\.count) == [200, 200, 200, 200])
        let files = Set(questions.flatMap(\.self).map { $0.prefix(32) })
        #expect(files.count == 301)

        // Most of the large file is there, so it catches up at once, but not without a limit.
        let source = try vaults.makeSource("chunk", chunks: 1)
        for index in 0..<500 { try await phone.cloud.saveChunk(source, name: "\(large[0].hex)-\(index)") { _ in } }
        await phone.engine.setShown(Set(large))
        await nextRound(phone)
        let new = await self.questions().dropFirst(4)
        #expect(new.map(\.count) == [200, 200, 100])
        #expect(Set(new.flatMap(\.self)).count == 500)
        #expect(new.allSatisfy { $0 != $0.sorted() })
        await phone.close()
    }

    @Test func nothingIsAskedWhenNobodyLooks() async throws {
        let phone = try await Device("phone", vaults, cloud, clock: clock, time: time)
        await phone.sync()
        let folder = try await phone.vault.createFolder(named: "A", in: nil).id
        let files = try await announce(2, chunks: 3, by: phone)
        await phone.sync()
        _ = try await phone.vault.move(files[0], into: folder)
        await phone.sync()
        #expect(await questions().isEmpty)

        // The folder of the first one.
        await phone.engine.setShown([folder])
        await roundEnds(phone)
        #expect(await questions().map { Set($0.map { $0.prefix(32) }) } == [[files[0].hex.prefix(32)]])

        /// Nothing in a minute, and no wait for another round is left.
        func expectSilence(_ change: () async -> Void) async {
            let count = await questions().count
            await change()
            for _ in 0..<3 {
                clock.advance(by: Self.interval)
                time.advance(by: Self.interval)
                try? await Task.sleep(for: .milliseconds(10))
            }
            await phone.engine.waitUntilIdle()
            #expect(await questions().count == count)
            #expect(!time.waits.contains(Self.interval))
        }
        await expectSilence { await phone.engine.setShown([]) }
        await phone.engine.setShown([files[1]])
        await roundEnds(phone)
        #expect(await questions().count == 2)
        await expectSilence { await phone.engine.pauseTransfers() }
        await phone.engine.resumeTransfers()
        await roundEnds(phone)
        #expect(await questions().count == 3)
        await expectSilence { await phone.engine.attach(nil) }
        #expect(try await phone.state.uploadsElsewhere.isEmpty)
        // What was on the screen before the lock does not count after it.
        await expectSilence {
            await phone.engine.attach(phone.vault)
            await phone.engine.syncNow()
        }
        await phone.close()
    }

    // MARK: Failures

    @Test func serverDecidesHowLongToWait() async throws {
        let phone = try await Device("phone", vaults, cloud, clock: clock, time: time)
        await phone.sync()
        let file = try await announce(1, chunks: 3, by: phone)[0]
        await phone.sync()
        func fail(_ error: CloudError) async { await cloud.fail(.before(error), at: cloud.calls.count + 1) }

        await fail(.throttled(after: 700))
        await phone.engine.setShown([file])
        await roundEnds(phone, next: 700)
        #expect(try await phone.state.pause == nil)
        // Neither another folder nor a lock makes the wait shorter.
        await phone.engine.setShown([])
        await phone.engine.attach(nil)
        await phone.engine.attach(phone.vault)
        await phone.engine.setShown([file])
        #expect(time.waits.filter { $0 == 700 }.count == 1)
        #expect(await questions().count == 1)

        await phone.engine.syncNow()
        await roundEnds(phone, next: 700)
        let next = await cloud.calls.count + 1
        await cloud.fail(.before(.other(code: 1)), at: next)
        // The second failure in a row. The regular cycle after 900 seconds is not due yet.
        await nextRound(phone, after: 700, next: 80)
        await fail(.offline)
        await nextRound(phone, after: 80)
        // Another request was told to wait.
        await phone.engine.publisher.setWaiting(
            UUID(), because: .throttled(after: 500), for: 0,
            until: clock.now.addingTimeInterval(500 + Self.interval))
        let count = await questions().count
        await nextRound(phone, next: 500)
        #expect(await questions().count == count)
        await phone.close()
    }

    /// The icon must not wait for the next question, which may be far away.
    @Test func iconStandsAlsoDuringALongWait() async throws {
        let gate = Gate(chunks: 2)
        let upload = try await startUpload(gate)
        let (mac, phone) = (upload.mac, upload.phone)
        let file = upload.file
        #expect(await eventually { await cloud.names(in: .chunks).count == 2 })
        await phone.engine.setShown([file])
        await roundEnds(phone)
        await open(gate, 4)
        await nextRound(phone)
        // It begins to wait in a task of its own. If the time passed before that, it would end later by as much.
        let motionEnd = SyncConfiguration().elsewherePatience + 1
        #expect(await eventually { time.waits.contains(motionEnd) }, "\(time.waits)")
        await phone.engine.publisher.setWaiting(
            UUID(), because: .throttled(after: 700), for: 0,
            until: clock.now.addingTimeInterval(700 + Self.interval))
        await nextRound(phone, next: 700)
        #expect(try await phone.state.movingElsewhere == [file])
        let count = await questions().count

        clock.advance(by: 170)
        time.advance(by: 170)
        #expect(await eventually { (try? await phone.state.movingElsewhere.isEmpty) == true })
        #expect(try await percent(file, on: phone) == 40)
        #expect(await questions().count == count)
        for device in [mac, phone] { await device.close() }
        #expect(time.waits.isEmpty)
    }

    /// A question without an answer holds nothing else.
    @Test func syncDoesNotWaitForTheQuestion() async throws {
        let phone = try await Device("phone", vaults, cloud, clock: clock, time: time)
        await phone.sync()
        let file = try await announce(1, chunks: 3, by: phone)[0]
        await phone.sync()
        await cloud.setBeforeCall { call in
            guard call.operation == .existing, call.names.contains("\(file.hex)-0") else { return }
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        }
        await phone.engine.setShown([file])
        #expect(await eventually { await questions().count == 1 })
        let own = try await phone.importFile("own.jpg", chunks: 3, vaults).id
        await phone.sync()
        #expect(try await phone.vault.status(of: own).state == .onDevice)
        await phone.close()
        #expect(time.waits.isEmpty)
    }

    /// The cycle that is being cancelled must not start the questions again.
    @Test func stopEndsTheQuestions() async throws {
        let phone = try await Device("phone", vaults, cloud, clock: clock, time: time)
        await phone.sync()
        let file = try await announce(1, chunks: 3, by: phone)[0]
        await phone.sync()
        await phone.engine.setShown([file])
        await roundEnds(phone)
        let isHeld = Mutex(false)
        await cloud.setBeforeCall { call in
            guard call.operation == .changes else { return }
            isHeld.withLock { $0 = true }
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        }
        await phone.engine.startCycle()
        #expect(await eventually { isHeld.withLock { $0 } })
        await phone.engine.stop()
        // Time enough for a question that should not come.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await questions().count == 1)
        #expect(time.waits.isEmpty)
        await phone.close()
    }

    @Test func deletedFileIsForgotten() async throws {
        let gate = Gate(chunks: 4)
        let upload = try await startUpload(gate)
        let (mac, phone) = (upload.mac, upload.phone)
        let file = upload.file
        #expect(await eventually { await cloud.names(in: .chunks).count == 4 })
        await phone.engine.setShown([file])
        await roundEnds(phone)
        #expect(try await percent(file, on: phone) == 40)
        try await mac.vault.moveToTrash(file)
        try await mac.vault.deletePermanently(file)
        gate.change { ($0.chunks, $0.entry) = (10, true) }
        await mac.sync()
        await phone.sync()
        let count = await questions().count
        await nextRoundOrEnd(phone)
        #expect(try await phone.state.uploadsElsewhere.isEmpty)
        #expect(await questions().count == count)
        await #expect(throws: StorageError.itemNotFound) { try await phone.vault.item(file) }
        for device in [mac, phone] { await device.close() }
    }
}
