import Foundation
import SealedSealCore
import SealedSealFakeCloud
import Synchronization
import Testing

@testable import SealedSealStorage
@testable import SealedSealSync

/// Every image and video gets the same made-up thumbnail; other files get none.
private struct FixedThumbnail: ThumbnailRendering {
    func render(_ source: URL, named name: String, kind: EntryKind) async -> Data? {
        [.photo, .video].contains(kind) ? Data("thumbnail".utf8) : nil
    }
}

final class TestClock: Sendable {
    private struct Hold { var (isOn, stopsVault) = (false, false) }

    private let time = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    private let hold = Mutex(Hold())

    var now: Date {
        while hold.withLock({
            $0.stopsVault = $0.isOn
            return $0.isOn
        }) { usleep(1000) }
        return time.withLock { $0 }
    }

    func advance(by seconds: Double) { time.withLock { $0 += seconds } }

    /// Until `release`, a vault that asks for the time stops there, as during other long work.
    func holdVault() { hold.withLock { $0.isOn = true } }
    func release() { hold.withLock { $0.isOn = false } }
    var stopsVault: Bool { hold.withLock { $0.stopsVault } }
}

/// Time that passes only when the test says so.
final class ManualTime: Sendable {
    private struct Wait {
        let end: Double
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct Content {
        var now = 0.0
        var waits: [UUID: Wait] = [:]
        var cancelled: Set<UUID> = []
    }

    private let content = Mutex(Content())

    /// Seconds from now to the end of each wait.
    var waits: [Double] { content.withLock { content in content.waits.values.map { $0.end - content.now }.sorted() } }

    func sleep(_ seconds: Double) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isCancelled = content.withLock {
                    if $0.cancelled.contains(id) { return true }
                    $0.waits[id] = Wait(end: $0.now + seconds, continuation: continuation)
                    return false
                }
                if isCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let wait = content.withLock {
                $0.cancelled.insert(id)
                return $0.waits.removeValue(forKey: id)
            }
            wait?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by seconds: Double) {
        let ended = content.withLock { content in
            content.now += seconds
            let ended = content.waits.filter { $0.value.end <= content.now }
            for id in ended.keys { content.waits[id] = nil }
            return ended.values
        }
        for wait in ended { wait.continuation.resume() }
    }

    /// Until exactly these waits are left.
    func waitUntil(_ expected: [Double]) async {
        while waits != expected { await Task.yield() }
    }
}

/// The temporary directory with the vault of each device, all with the same key.
final class TestVaults: Sendable {
    static let chunkSize = 1024
    static let configuration = StorageConfiguration(cacheLimitBytes: 1_000_000, keepEverythingLocal: false)

    let directory: URL
    let header: VaultHeader
    let key: VaultKey

    init() throws {
        directory = FileManager.default.testDirectory.appending(path: "SealedSealSyncTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Weak parameters, only to keep the tests quick.
        let kdf = KDFParameters(salt: KDFParameters.standard().salt, opsLimit: 1, memLimitBytes: 8 * 1024 * 1024)
        let vault = try VaultHeader.create(password: "password", kdf: kdf)
        (header, key) = (vault.header, vault.vaultKey)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// Opens the vault with this name, or creates it.
    func open(_ name: String, clock: TestClock? = nil) throws -> VaultStore {
        let root = directory.appending(path: name)
        var environment = StorageEnvironment(chunkSize: Self.chunkSize, thumbnails: FixedThumbnail())
        if let clock { environment.now = { clock.now } }
        if FileManager.default.fileExists(atPath: root.path) {
            return try VaultStore.open(
                at: root, vaultKey: key, configuration: Self.configuration, environment: environment)
        }
        return try VaultStore.create(
            at: root, header: header, vaultKey: key, configuration: Self.configuration, environment: environment)
    }

    func copy(_ name: String, to other: String) throws {
        try FileManager.default.copyItem(at: directory.appending(path: name), to: directory.appending(path: other))
    }

    func makeSource(_ name: String, chunks: Int) throws -> URL {
        let url = directory.appending(path: "\(UUID().uuidString)-\(name)")
        try Self.content(chunks: chunks).write(to: url)
        return url
    }

    static func content(chunks: Int) -> Data {
        Data((0..<chunks * chunkSize).map { UInt8(truncatingIfNeeded: $0 / 7) })
    }
}

/// One device with its vault, connection and engine.
struct Device: Sendable {
    let name: String
    let vault: VaultStore
    let store: SyncStore
    let cloud: FakeDevice
    let engine: SyncEngine

    /// Without real waiting. With `failsOnce` the first request that would be repeated ends the work instead, as if the
    /// app ended there.
    init(
        _ name: String, _ vaults: TestVaults, _ cloud: FakeCloud,
        configuration: SyncConfiguration = SyncConfiguration(),
        failsOnce: Bool = false, clock: TestClock = TestClock(), vaultClock: TestClock? = nil,
        retry: RetryPolicy? = nil, time: ManualTime? = nil,
        freeBytes: (@Sendable () -> Int64?)? = nil, daemon: FakeDaemon? = nil, network: NetworkKind = .wifi
    ) async throws {
        self.name = name
        vault = try vaults.open(name, clock: vaultClock)
        store = try SyncStore(root: vaults.directory.appending(path: name))
        self.cloud = await cloud.device(daemon: daemon)
        let retry =
            retry
            ?? RetryPolicy(sleep: { _ in
                if failsOnce { throw CancellationError() }
                await Task.yield()
            })
        var sleep: (@Sendable (Double) async throws -> Void)?
        if let time { sleep = { try await time.sleep($0) } }
        engine = SyncEngine(
            store: store, cloud: self.cloud, configuration: configuration, retry: retry, now: { clock.now },
            sleep: sleep, freeBytes: freeBytes, network: network)
        await engine.attach(vault)
    }

    /// Cycles and transfers until nothing is left to do.
    func sync() async {
        await engine.syncNow()
        await engine.waitUntilIdle()
    }

    func close() async {
        await engine.stop()
        await vault.close()
    }

    /// The system ends the app, so nothing is cancelled and nobody is told.
    func die() async {
        cloud.close()
        await close()
    }

    func importFile(_ name: String, chunks: Int, _ vaults: TestVaults) async throws -> CatalogEntry {
        try await vault.importFile(at: vaults.makeSource(name, chunks: chunks), named: name)
    }

    /// The current state, the first one of a new stream.
    var state: SyncState {
        get async throws {
            var states = engine.states.makeAsyncIterator()
            return try #require(await states.next())
        }
    }

    /// Nothing is left to do and nothing is wrong. How much has arrived does not matter.
    var isSettled: Bool {
        get async throws {
            var expected = SyncState()
            let state = try await state
            expected.checkedAt = state.checkedAt
            (expected.thumbnailVersion, expected.contentVersion) = (state.thumbnailVersion, state.contentVersion)
            expected.replacedThumbnailVersion = state.replacedThumbnailVersion
            expected.finishedFiles = state.finishedFiles
            return state == expected
        }
    }
}

extension FakeCloud {
    func saves(in zone: CloudZone) -> [[String]] {
        calls.filter { $0.operation == .save && $0.zone == zone }.map(\.names)
    }

    func sentChunks() -> [String] { calls.filter { $0.operation == .saveChunk }.flatMap(\.names) }

    /// `content` of the entries, without the header.
    func contents() -> [String: Int] {
        records(in: .catalog).filter { $0.key != SyncStore.headerName }.compactMapValues(\.content)
    }
}
