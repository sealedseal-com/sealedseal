import Foundation
import SealedSealCore
import SealedSealFakeCloud
import Synchronization
import Testing

@testable import SealedSealStorage
@testable import SealedSealSync

/// Time that runs faster than the real one.
private struct FastTime: Sendable {
    let speed: Double
    let start = ContinuousClock.now

    var seconds: Double { (ContinuousClock.now - start) / .seconds(1) * speed }
    var date: Date { Date(timeIntervalSince1970: 1_800_000_000 + seconds) }
    func sleep(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds / speed)) }
}

/// A line that carries one thing after another, in the order they came.
private actor Line {
    private var isBusy = false
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []

    func enter() async throws {
        if !isBusy { return isBusy = true }
        let id = UUID()
        let hasEntered = await withTaskCancellationHandler {
            await withCheckedContinuation { waiting.append((id, $0)) }
        } onCancel: {
            Task { await self.giveUp(id) }
        }
        if !hasEntered { throw CancellationError() }
    }

    func leave() {
        if waiting.isEmpty { isBusy = false } else { waiting.removeFirst().continuation.resume(returning: true) }
    }

    private func giveUp(_ id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        waiting.remove(at: index).continuation.resume(returning: false)
    }
}

/// The connection of a device where every request takes time. With `line` it also waits for its turn behind the chunks.
private final class SlowDevice: CloudDatabase {
    let inner: FakeDevice
    private let time: FastTime
    private let line: Line?
    private let latency: Double
    let fetches = Mutex<[Double]>([])
    let onSave: @Sendable () -> Void

    init(_ inner: FakeDevice, _ time: FastTime, latency: Double, line: Line?, onSave: @escaping @Sendable () -> Void) {
        (self.inner, self.time, self.latency, self.line, self.onSave) = (inner, time, latency, line, onSave)
    }

    private func slow<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try await line?.enter()
        do {
            try await time.sleep(latency)
            let value = try await body()
            await line?.leave()
            return value
        } catch {
            await line?.leave()
            throw error
        }
    }

    var backgroundUploads: (any BackgroundUploads)? { inner.backgroundUploads }
    func accountID() async throws -> String { try await inner.accountID() }
    func zoneIDs() async throws -> [CloudZone: Data] { try await slow { try await self.inner.zoneIDs() } }
    func createZones(_ zones: Set<CloudZone>) async throws {
        try await slow { try await self.inner.createZones(zones) }
    }
    func subscribe() async throws { try await slow { try await self.inner.subscribe() } }
    func changes(in zone: CloudZone, since token: Data?) async throws -> CloudPage {
        if zone == .catalog { fetches.withLock { $0.append(time.seconds) } }
        return try await slow { try await self.inner.changes(in: zone, since: token) }
    }
    func save(
        _ records: [CloudRecord], in zone: CloudZone, policy: SavePolicy
    ) async throws -> [String: Result<Data, CloudError>] {
        let answer = try await slow { try await self.inner.save(records, in: zone, policy: policy) }
        if zone == .catalog { onSave() }
        return answer
    }
    func saveChunk(_ file: URL, name: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await inner.saveChunk(file, name: name, progress: progress)
    }
    func loadChunk(_ name: String, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try await slow { try await self.inner.loadChunk(name, progress: progress) }
    }
    func record(_ name: String, in zone: CloudZone) async throws -> CloudRecord? {
        try await slow { try await self.inner.record(name, in: zone) }
    }
    func existing(_ names: [String], in zone: CloudZone) async throws -> Set<String> {
        try await slow { try await self.inner.existing(names, in: zone) }
    }
    func delete(_ names: [String], in zone: CloudZone) async throws {
        try await slow { try await self.inner.delete(names, in: zone) }
    }
}

/// What the owner did in #253, with a fake cloud. Prints measurements, so it runs only when asked: `SIMULATE=1`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SIMULATE"] != nil))
struct CatalogSimulation {
    enum Scenario: String, CaseIterable, Sendable {
        case noNotifications, notifications, sharedLine, standingSubscription, accountLostForMoment
    }

    /// What the owner wants to be the same everywhere. Dates are left out, because their last digits change when stored.
    private struct Place: Equatable {
        let parent: FileID?
        let name: String
        let isInTrash: Bool
        init(_ entry: CatalogEntry) { (parent, name, isInTrash) = (entry.parentID, entry.name, entry.trashedAt != nil) }
    }

    private struct Change {
        let id: FileID
        let entry: Place
        let time: Double
    }

    private final class Log: Sendable {
        let changes = Mutex<[Change]>([])
        let isOver = Mutex(false)
        let importEnd = Mutex(0.0)
        func add(_ entry: CatalogEntry, _ time: Double) {
            changes.withLock { $0.append(Change(id: entry.id, entry: Place(entry), time: time)) }
        }
    }

    /// 30 videos of 48 MB and 100 photos of up to 4 MB as quickly as it goes, folders and moves for 400 seconds, 20 Mbit/s.
    private static func use(
        _ phone: SyncEngine, _ vault: VaultStore, _ vaults: TestVaults, _ time: FastTime, _ log: Log
    ) async throws {
        var (items, folders): ([FileID], [FileID]) = ([], [])
        var (imported, nextMove) = (0, 30.0)
        while time.seconds < 400 {
            if imported < 130 {
                let isVideo = imported % 13 < 3
                let name = isVideo ? "\(imported).mov" : "\(imported).jpg"
                let entry = try await vault.importFile(
                    at: vaults.makeSource(name, chunks: isVideo ? 12 : 1), named: name)
                imported += 1
                log.importEnd.withLock { $0 = time.seconds }
                items.append(entry.id)
                log.add(entry, time.seconds)
                await phone.vaultChanged()
            }
            if time.seconds >= nextMove {
                nextMove += 20
                let folder = try await vault.createFolder(named: "Folder \(folders.count)", in: nil)
                folders.append(folder.id)
                log.add(folder, time.seconds)
                await phone.vaultChanged()
                for _ in 0..<3 {
                    guard let item = items.randomElement() else { break }
                    log.add(try await vault.move(item, into: folder.id), time.seconds)
                    await phone.vaultChanged()
                }
            }
            try await time.sleep(0.5)
        }
        log.isOver.withLock { $0 = true }
    }

    // swiftlint:disable:next function_body_length
    @Test(.timeLimit(.minutes(5)), arguments: Scenario.allCases) func measure(_ scenario: Scenario) async throws {
        let (vaults, cloud, time, log) = (try TestVaults(), FakeCloud(), FastTime(speed: 25), Log())
        let line = Line()
        await cloud.setDuringTransfer { call, progress in
            guard call.operation == .saveChunk else { return }
            try await line.enter()
            progress(0.3)
            try? await time.sleep(0.85)
            progress(0.7)
            try? await time.sleep(0.85)
            await line.leave()
        }
        if scenario == .accountLostForMoment {
            let count = Mutex(0)
            await cloud.setFailure(.notSignedIn) { call in
                call.operation == .saveChunk
                    && count.withLock {
                        $0 += 1
                        return $0 == 50
                    }
            }
        }
        let daemon = await FakeDaemon(cloud)
        let (saved, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let isSharing = scenario == .sharedLine
        let phoneCloud = SlowDevice(
            await cloud.device(daemon: daemon), time, latency: 0.3, line: isSharing ? line : nil
        ) { signal.yield() }
        let macCloud = SlowDevice(await cloud.device(), time, latency: 0.3, line: nil) {}
        func makeEngine(_ name: String, _ cloud: SlowDevice) throws -> SyncEngine {
            SyncEngine(
                store: try SyncStore(root: vaults.directory.appending(path: name)), cloud: cloud,
                retry: RetryPolicy(sleep: { try await time.sleep($0) }), now: { time.date },
                sleep: { try await time.sleep($0) })
        }
        let (phoneVault, macVault) = (try vaults.open("Phone"), try vaults.open("Mac"))
        let (phone, mac) = (try makeEngine("Phone", phoneCloud), try makeEngine("Mac", macCloud))
        await phone.attach(phoneVault)
        await mac.attach(macVault)
        await phone.syncNow()
        await mac.syncNow()
        // Both apps are open.
        for engine in [phone, mac] { await engine.setVisible(true) }
        if scenario == .standingSubscription { phoneCloud.inner.holdSubscribing(true) }
        if scenario == .standingSubscription { await phone.forgetSubscription() }

        let notifications = Task {
            for await _ in saved where scenario != .noNotifications {
                try await time.sleep(2)
                await mac.startCycle()
            }
        }
        let user = Task { try await Self.use(phone, phoneVault, vaults, time, log) }

        let store = try SyncStore(root: vaults.directory.appending(path: "Phone"))
        var (delays, done): ([Double], Int) = ([], 0)
        var (samples, different, claimed, claimedByA) = (0, 0, 0, 0)
        var (since, longest): (Double?, Double) = (nil, 0)
        var (finished, longestFinished): ([FileID: Double], Double) = ([:], 0)
        var equalAt: Double?
        while time.seconds < 1400 {
            let isOver = log.isOver.withLock { $0 }
            let here = try await phoneVault.allEntries().mapValues(Place.init)
            let there = try await macVault.allEntries().mapValues(Place.init)
            let now = time.seconds
            await mac.setShown(Set(there.keys))
            let waiting = log.changes.withLock { changes in
                let result = changes
                changes = changes.filter { there[$0.id] != $0.entry && here[$0.id] == $0.entry }
                return result
            }
            for change in waiting where there[change.id] == change.entry {
                delays.append(now - change.time)
                done += 1
            }
            samples += 1
            if here == there {
                since = nil
                if isOver, equalAt == nil { equalAt = now }
            } else {
                different += 1
                since = since ?? now
                longest = max(longest, now - (since ?? now))
                if await saysSynchronized(mac, at: time.date) { claimed += 1 }
                if await saysSynchronized(phone, at: time.date) { claimedByA += 1 }
            }
            let complete = Set(try await store.contentsToComplete())
            finished = finished.filter { complete.contains($0.key) }
            for id in complete { finished[id] = finished[id] ?? now }
            longestFinished = max(longestFinished, finished.values.map { now - $0 }.max() ?? 0)
            if isOver, equalAt != nil, now > 1000 { break }
            try await time.sleep(2)
        }
        _ = try await user.value
        notifications.cancel()
        delays.sort()
        let left = log.changes.withLock { $0.count }
        let fetches = phoneCloud.fetches.withLock { $0.map { Int($0) } }
        func part(_ share: Double) -> Int { delays.isEmpty ? -1 : Int(delays[Int(Double(delays.count - 1) * share)]) }
        print(
            """
            SIM \(scenario.rawValue): change to B median \(part(0.5)) s, 90 % \(part(0.9)) s, max \(part(1)) s, \
            arrived \(done), never \(left); different \(different * 100 / samples) % of samples, longest \(Int(longest)) s; \
            B says synchronized in \(claimed * 100 / max(1, different)) % of them, A in \
            \(claimedByA * 100 / max(1, different)) %; \
            equal after the last change at \(equalAt.map { Int($0) } ?? -1) s \
            (last change 400 s, last import \(Int(log.importEnd.withLock { $0 })) s); \
            finished file waited up to \(Int(longestFinished)) s; \
            A fetched \(fetches.count) times at \(fetches), B \(macCloud.fetches.withLock { $0.count }) times
            """)
        phoneCloud.inner.holdSubscribing(false)
        await phone.stop()
        await mac.stop()
        await phoneVault.close()
        await macVault.close()
    }
}

extension SyncEngine {
    fileprivate func forgetSubscription() { isSubscribed = false }
}

/// As the interface decides it.
private func saysSynchronized(_ engine: SyncEngine, at date: Date) async -> Bool {
    var states = engine.states.makeAsyncIterator()
    guard let state = await states.next(), let checkedAt = state.checkedAt else { return false }
    return state.phase == .idle && state.pause == nil && state.failure == nil && state.waitingChanges == 0
        && state.waitingBytes == 0 && !state.hasFilesToFinish && state.unreadableItems == 0
        && state.itemsWithoutFolder == 0 && date.timeIntervalSince(checkedAt) < 60
}
