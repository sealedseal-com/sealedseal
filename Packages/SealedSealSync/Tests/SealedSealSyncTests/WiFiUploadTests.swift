import Network
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import Synchronization
import Testing

@testable import SealedSealCloudKit
@testable import SealedSealSync

/// Large files wait for Wi-Fi (#239). A file of more than three chunks is large here.
@Suite(.timeLimit(.minutes(2))) struct WiFiUploadTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()
    private let daemon: FakeDaemon
    /// Chunks wait in the daemon while it is closed.
    private let isHeld = Hold()

    private final class Hold: Sendable {
        private let state = Mutex(false)
        var isOn: Bool {
            get { state.withLock { $0 } }
            set { state.withLock { $0 = newValue } }
        }
    }

    init() async throws {
        vaults = try TestVaults()
        daemon = await FakeDaemon(cloud)
        await cloud.setBeforeCall { [isHeld] call in
            guard call.operation == .saveChunk, !call.names[0].hasSuffix("-0") else { return }
            while isHeld.isOn, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(2)) }
        }
    }

    private func phone(
        _ network: NetworkKind = .cellular, waits: Bool = true, limit: Int = 3 * TestVaults.chunkSize,
        clock: TestClock = TestClock(), time: ManualTime? = nil
    ) async throws -> Device {
        var configuration = SyncConfiguration()
        (configuration.largeFilesWaitForWiFi, configuration.largeFile) = (waits, Int64(limit))
        (configuration.handedChunks, configuration.handedOperations, configuration.reservedOperations) = (4, 3, 1)
        return try await Device(
            "Phone", vaults, cloud, configuration: configuration, clock: clock, time: time, daemon: daemon,
            network: network)
    }

    private func change(_ device: Device, to behavior: FakeDaemon.WithoutWiFi?) async {
        daemon.setCellular(behavior)
        await device.engine.networkChanged(to: behavior == nil ? .wifi : .cellular)
    }

    private func eventually(_ condition: () async throws -> Bool) async rethrows -> Bool {
        let end = ContinuousClock.now + .seconds(30)
        while ContinuousClock.now < end {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    /// Waits until the entries of so many files say that they are complete.
    private func completes(_ count: Int) async -> Bool {
        await eventually { await cloud.contents().values.count { $0 == 1 } == count }
    }

    private func sent(of file: CatalogEntry) async -> Int {
        await cloud.sentChunks().count { $0.hasPrefix(file.id.hex) }
    }

    private func expectNothingOverCellular(of file: CatalogEntry) {
        #expect(!daemon.sentOverCellular.contains { $0.hasPrefix(file.id.hex) })
    }

    // MARK: The limit

    @Test func largeIsOverFiftyMillionBytes() {
        #expect(SyncConfiguration().largeFile == 50_000_000)
        #expect(!SyncConfiguration().largeFilesWaitForWiFi)
    }

    @Test(arguments: [true, false]) func onlyFileOverLimitWaits(isOver: Bool) async throws {
        daemon.setCellular(.waits)
        let device = try await phone(limit: 5 * TestVaults.chunkSize - (isOver ? 1 : 0))
        await device.engine.syncNow()
        let file = try await device.importFile("a.mov", chunks: 5, vaults)
        await device.engine.transferRequested()
        let state = try await device.state
        #expect(state.waitingForWiFi == (isOver ? [file.id] : []))
        #expect(state.wifiBytes == (isOver ? state.waitingBytes : 0))
        await device.engine.syncNow()
        if isOver {
            #expect(try await eventually { try await device.store.handovers().flatMap(\.chunks).count == 5 })
            #expect(await sent(of: file) == 0)
            await change(device, to: nil)
            #expect(try await device.state.waitingForWiFi.isEmpty)
        }
        #expect(await completes(1))
        await device.sync()
        #expect(await sent(of: file) == 5)
        #expect(daemon.sentOverCellular.count == (isOver ? 0 : 5))
        #expect(try await device.state.waitingBytes == 0)
        await device.close()
    }

    // MARK: Next to other files

    /// More operations of the large file wait than may run at once.
    @Test(arguments: FakeDaemon.WithoutWiFi.allCases)
    func smallFilesPassWaitingLargeOne(_ behavior: FakeDaemon.WithoutWiFi) async throws {
        daemon.setCellular(behavior)
        let device = try await phone()
        await device.engine.syncNow()
        let large = try await device.importFile("a.mov", chunks: 20, vaults)
        for name in ["b.jpg", "c.jpg"] { _ = try await device.importFile(name, chunks: 1, vaults) }
        await device.engine.syncNow()
        #expect(await completes(2))
        // One more after the system has refused or kept the large one.
        _ = try await device.importFile("d.pdf", chunks: 3, vaults)
        await device.engine.syncNow()
        #expect(await completes(3))
        #expect(
            try await eventually {
                let state = try await device.state
                return state.phase == .idle && state.wifiBytes > 0 && state.waitingBytes == state.wifiBytes
            })
        #expect(try await device.state.pause == nil)
        #expect(try await device.state.failure == nil)
        #expect(await sent(of: large) == 0)
        // Refused operations are not tried again and again, and the system has nothing to go on with.
        if behavior == .fails {
            await device.engine.waitUntilIdle()
            #expect(daemon.known.isEmpty)
            #expect(try await !device.state.isHandedOver)
        }

        await change(device, to: nil)
        #expect(await completes(4))
        await device.sync()
        #expect(await sent(of: large) == 20)
        expectNothingOverCellular(of: large)
        #expect(try await device.isSettled)
        await device.close()
    }

    @Test func withoutConnectionNothingWaitsForWiFi() async throws {
        let device = try await phone()
        await device.engine.syncNow()
        let file = try await device.importFile("a.mov", chunks: 5, vaults)
        await device.engine.transferRequested()
        #expect(try await device.state.waitingForWiFi == [file.id])
        await device.engine.networkChanged(to: .offline)
        #expect(try await device.state.waitingForWiFi.isEmpty)
        #expect(try await device.state.wifiBytes == 0)
        await device.close()
    }

    // MARK: Changes during the upload

    @Test(arguments: FakeDaemon.WithoutWiFi.allCases)
    func uploadStopsWithoutWiFiAndGoesOn(_ behavior: FakeDaemon.WithoutWiFi) async throws {
        let device = try await phone(.wifi)
        await device.engine.syncNow()
        isHeld.isOn = true
        let file = try await device.importFile("a.mov", chunks: 8, vaults)
        await device.engine.syncNow()
        #expect(await eventually { await sent(of: file) == 3 })
        await change(device, to: behavior)
        #expect(try await device.state.waitingForWiFi == [file.id])
        #expect(try await device.state.moving.isEmpty)
        // The chunk that is on its way in each operation arrives.
        isHeld.isOn = false
        #expect(await eventually { await cloud.names(in: .chunks).count == 3 })
        #expect(await sent(of: file) == 3)
        await change(device, to: nil)
        #expect(await completes(1))
        await device.sync()
        #expect(await sent(of: file) == 8)
        #expect(daemon.sentOverCellular.isEmpty)
        #expect(try await device.isSettled)
        await device.close()
    }

    @Test(arguments: FakeDaemon.WithoutWiFi.allCases)
    func turningRuleOffSendsWaitingFile(_ behavior: FakeDaemon.WithoutWiFi) async throws {
        daemon.setCellular(behavior)
        let device = try await phone()
        await device.engine.syncNow()
        let file = try await device.importFile("a.mov", chunks: 8, vaults)
        await device.engine.syncNow()
        await device.engine.setLargeFilesWaitForWiFi(false)
        #expect(try await device.state.waitingForWiFi.isEmpty)
        #expect(await completes(1))
        #expect(await sent(of: file) == 8 && daemon.sentOverCellular.count == 8)
        await device.sync()
        #expect(try await device.isSettled)
        await device.close()
    }

    /// The operation on its way is cancelled, and iCloud is asked what it has before the rest is sent.
    @Test func turningRuleOnStopsUploadOverCellular() async throws {
        daemon.setCellular(.waits)
        let device = try await phone(waits: false)
        await device.engine.syncNow()
        isHeld.isOn = true
        let file = try await device.importFile("a.mov", chunks: 4, vaults)
        await device.engine.syncNow()
        #expect(await eventually { await sent(of: file) == 2 })
        let (first, before) = (daemon.known, await cloud.calls.count)
        await device.engine.setLargeFilesWaitForWiFi(true)
        #expect(await eventually { !daemon.known.isEmpty && daemon.known.isDisjoint(with: first) })
        #expect(try await device.store.handovers().map(\.allowsCellular) == [false])
        // The first chunk is confirmed by the answer, not by the progress.
        #expect(try await device.store.nextUpload()?.chunks == [1, 2, 3])
        let asked = await cloud.calls.dropFirst(before).filter { $0.operation == .existing && $0.zone == .chunks }
        #expect(asked.map { Set($0.names) } == [Set((1...3).map { "\(file.id.hex)-\($0)" })])

        isHeld.isOn = false
        await change(device, to: nil)
        #expect(await completes(1))
        #expect(daemon.sentOverCellular.count == 2)
        await device.sync()
        #expect(try await device.isSettled)
        await device.close()
    }

    /// There is no operation to cancel yet.
    @Test func ruleTurnedOnBeforeStartHoldsForOperation() async throws {
        daemon.setCellular(.waits)
        let device = try await phone(waits: false)
        await device.engine.syncNow()
        daemon.setBeforeSend { [engine = device.engine] in await engine.setLargeFilesWaitForWiFi(true) }
        _ = try await device.importFile("a.mov", chunks: 4, vaults)
        await device.engine.syncNow()
        #expect(try await eventually { try await device.store.handovers().map(\.allowsCellular) == [false] })
        #expect(daemon.known.count == 1 && daemon.sentOverCellular.isEmpty)
        await change(device, to: nil)
        #expect(await completes(1))
        #expect(daemon.sentOverCellular.isEmpty)
        await device.sync()
        #expect(try await device.isSettled)
        await device.close()
    }

    /// As after the update of an app whose operations knew no rule.
    @Test func operationsFromBeforeRuleAreReplaced() async throws {
        daemon.setCellular(.waits)
        let old = try await phone(waits: false)
        await old.engine.syncNow()
        isHeld.isOn = true
        let file = try await old.importFile("a.mov", chunks: 4, vaults)
        await old.engine.syncNow()
        #expect(await eventually { await sent(of: file) == 2 })
        await old.die()

        let device = try await phone()
        await device.engine.syncNow()
        #expect(try await eventually { try await device.store.handovers().map(\.allowsCellular) == [false] })
        #expect(daemon.sentOverCellular.count == 2)
        isHeld.isOn = false
        await change(device, to: nil)
        #expect(await completes(1))
        await device.sync()
        #expect(try await device.isSettled)
        await device.close()
    }

    /// The system needs longer than one step of the watchdog to say how the cancelled operation ended.
    @Test func replacedOperationMayAnswerLate() async throws {
        daemon.setCellular(.waits)
        let old = try await phone(waits: false)
        await old.engine.syncNow()
        isHeld.isOn = true
        let file = try await old.importFile("a.mov", chunks: 4, vaults)
        await old.engine.syncNow()
        #expect(await eventually { await sent(of: file) == 2 })
        await old.die()

        let (time, clock) = (ManualTime(), TestClock())
        daemon.holdAttaching(true)
        let device = try await phone(clock: clock, time: time)
        await device.engine.syncNow()
        #expect(await eventually { daemon.attachCount == 1 })
        for _ in 0..<4 {
            #expect(await eventually { time.waits.first == Watchdog.step })
            clock.advance(by: Watchdog.step)
            time.advance(by: Watchdog.step)
        }
        #expect(await eventually { time.waits.first == Watchdog.step })
        #expect(daemon.attachCount == 1)
        daemon.holdAttaching(false)
        #expect(try await eventually { try await device.store.handovers().map(\.allowsCellular) == [false] })
        isHeld.isOn = false
        await change(device, to: nil)
        #expect(await completes(1))
        await device.close()
    }

    // MARK: The exception

    /// Both files share an operation. The exception holds also for the next start of the app and ends with the upload.
    @Test(arguments: [false, true]) func exceptionHoldsForOneFile(isRestarted: Bool) async throws {
        daemon.setCellular(.waits)
        var device = try await phone()
        await device.engine.syncNow()
        let allowed = try await device.importFile("a.mov", chunks: 6, vaults)
        let other = try await device.importFile("b.mov", chunks: 5, vaults)
        await device.engine.syncNow()
        #expect(try await eventually { try await device.store.handovers().count == 2 })
        if isRestarted {
            try await device.store.allowCellular(for: [allowed.id])
            await device.die()
            device = try await phone()
            await device.engine.syncNow()
        } else {
            try await device.engine.allowCellular(for: [allowed.id])
        }
        #expect(await completes(1))
        #expect(try await eventually { try await device.state.waitingForWiFi == [other.id] })
        #expect(await sent(of: allowed) == 6)
        expectNothingOverCellular(of: other)
        let meta = try SyncStore(root: vaults.directory.appending(path: "Phone"))
        #expect(try await meta.filesForWiFi(over: 0).keys.map(\.self) == [other.id])
        await change(device, to: nil)
        #expect(await completes(2))
        await device.sync()
        #expect(try await device.isSettled)
        await device.close()
    }

    // MARK: Watching

    /// Hours on cellular data are no standstill, neither for the operation nor for the user.
    @Test func waitingIsNoStandstill() async throws {
        daemon.setCellular(.waits)
        let (time, clock) = (ManualTime(), TestClock())
        let device = try await phone(clock: clock, time: time)
        await device.engine.syncNow()
        _ = try await device.importFile("a.mov", chunks: 4, vaults)
        await device.engine.syncNow()
        #expect(await eventually { !daemon.known.isEmpty })
        let first = daemon.known
        for _ in 0..<60 {
            #expect(await eventually { time.waits.first == Watchdog.step })
            clock.advance(by: Watchdog.step)
            time.advance(by: Watchdog.step)
        }
        #expect(await eventually { time.waits.first == Watchdog.step })
        #expect(daemon.known == first && !daemon.isIdle)
        #expect(try await device.state.pause == nil)
        await change(device, to: nil)
        #expect(await completes(1))
        await device.close()
    }

    @Test @MainActor func taskDoesNotRunForWaitingFiles() async throws {
        let id = try #require(FileID(hex: String(repeating: "ab", count: 16)))
        let task = FakeTransferTask()
        let transfer = BackgroundTransfer(target: NoTarget(), task: task, isActive: { true })
        var state = SyncState()
        (state.transferRequests, state.waitingBytes, state.wifiBytes) = (1, 2_000_000_000, 2_000_000_000)
        (state.waitingForWiFi, state.progress) = ([id], [id: 0])
        transfer.take(state)
        #expect(task.starts == 0)

        // Smaller files next to it.
        (state.transferRequests, state.waitingBytes, state.phase) = (2, 2_060_000_000, .sending)
        transfer.take(state)
        (state.waitingBytes, state.phase) = (2_000_000_000, .idle)
        transfer.take(state)
        #expect(task.shown.map(\.total) == [60_000_000, 60_000_000] && task.shown.last?.done == 60_000_000)
        #expect(task.results == [.complete])

        // Wi-Fi is lost during the upload.
        (state.transferRequests, state.wifiBytes, state.waitingForWiFi) = (3, 0, [])
        transfer.take(state)
        (state.wifiBytes, state.waitingForWiFi) = (2_000_000_000, [id])
        transfer.take(state)
        while task.results.count < 2 { await Task.yield() }
        #expect(task.shown.last?.done == 0 && task.results == [.complete, .incomplete])
    }

    // MARK: The network

    @Test func everythingButCellularIsWiFi() {
        func kind(_ uses: [NWInterface.InterfaceType], has: [NWInterface.InterfaceType]? = nil) -> NetworkKind {
            SyncTriggers.kind(isOnline: true, uses: uses.contains, has: has ?? uses)
        }
        #expect(kind([.wifi]) == .wifi && kind([.wiredEthernet]) == .wifi && kind([.other]) == .wifi)
        #expect(kind([.cellular]) == .cellular && kind([.wifi], has: [.wifi, .cellular]) == .wifi)
        // A VPN.
        #expect(kind([.other], has: [.other, .cellular]) == .cellular)
        #expect(kind([.other], has: [.other, .wifi, .cellular]) == .wifi)
        #expect(SyncTriggers.kind(isOnline: false, uses: { _ in true }, has: [.wifi]) == .offline)
    }
}

private actor NoTarget: SyncTarget {
    func setVisible(_ isVisible: Bool) {}
    func setRegistered(_ isRegistered: Bool) {}
    func sendChanges() {}
    func isAllHandedOver() -> Bool { false }

    func synchronize() {}
    func networkReturned() {}
    func networkChanged(to network: NetworkKind) {}
    func pauseTransfers() {}
    func resumeTransfers() {}
    func waitUntilIdle() {}
}
