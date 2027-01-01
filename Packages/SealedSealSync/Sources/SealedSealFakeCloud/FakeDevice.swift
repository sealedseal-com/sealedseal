import Foundation
import SealedSealStorage
import SealedSealSync
import Synchronization

/// The connection of one device to `FakeCloud`, with its own network and account.
public final class FakeDevice: CloudDatabase {
    private struct State {
        var account: String?
        var isOffline = false
        var isClosed = false
        var subscriptions = 0
        var holdsSubscribing = false
        var isSubscribing = false
    }

    private let cloud: FakeCloud
    private let state: Mutex<State>
    private let daemon: FakeDaemon?

    init(cloud: FakeCloud, account: String?, daemon: FakeDaemon?) {
        (self.cloud, self.daemon) = (cloud, daemon)
        state = Mutex(State(account: account))
    }

    public var account: String? { state.withLock { $0.account } }
    public var isOffline: Bool { state.withLock { $0.isOffline } }

    /// The process of the app is gone: nothing it asks for happens any more, and nothing it waits for comes.
    public func close() { state.withLock { $0.isClosed = true } }
    var isClosed: Bool { state.withLock { $0.isClosed } }

    public var backgroundUploads: (any BackgroundUploads)? {
        daemon.map { FakeBackgroundUploads(daemon: $0, device: self) }
    }

    /// Every call fails with `offline` until the network returns.
    public func setOffline(_ isOffline: Bool) { state.withLock { $0.isOffline = isOffline } }

    /// Each account has its own zones and records; `nil` signs out.
    public func signIn(to account: String?) { state.withLock { $0.account = account } }

    /// Successful calls of `subscribe`, which are not among the calls of the cloud.
    public var subscriptions: Int { state.withLock { $0.subscriptions } }

    /// `subscribe` gets no answer.
    public func holdSubscribing(_ isHeld: Bool) { state.withLock { $0.holdsSubscribing = isHeld } }
    public var isSubscribing: Bool { state.withLock { $0.isSubscribing } }

    public func subscribe() async throws {
        state.withLock { $0.isSubscribing = true }
        defer { state.withLock { $0.isSubscribing = false } }
        while state.withLock({ $0.holdsSubscribing }) { try await Task.sleep(for: .milliseconds(1)) }
        try state.withLock {
            if $0.isOffline { throw CloudError.offline }
            $0.subscriptions += 1
        }
    }

    public func accountID() async throws -> String { try await cloud.accountID(for: self) }

    public func zoneIDs() async throws -> [CloudZone: Data] { try await cloud.zoneIDs(for: self) }

    public func createZones(_ zones: Set<CloudZone>) async throws { try await cloud.createZones(zones, for: self) }

    public func changes(in zone: CloudZone, since token: Data?) async throws -> CloudPage {
        try await cloud.changes(in: zone, since: token, for: self)
    }

    public func save(
        _ records: [CloudRecord], in zone: CloudZone, policy: SavePolicy
    ) async throws -> [String: Result<Data, CloudError>] {
        try await cloud.save(records, in: zone, policy: policy, for: self)
    }

    public func saveChunk(
        _ file: URL, name: String, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        try await cloud.saveChunk(file, name: name, progress: progress, for: self)
    }

    public func loadChunk(_ name: String, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try await cloud.loadChunk(name, progress: progress, for: self)
    }

    public func record(_ name: String, in zone: CloudZone) async throws -> CloudRecord? {
        try await cloud.record(name, in: zone, for: self)
    }

    public func existing(_ names: [String], in zone: CloudZone) async throws -> Set<String> {
        try await cloud.existing(names, in: zone, for: self)
    }

    public func delete(_ names: [String], in zone: CloudZone) async throws {
        try await cloud.delete(names, in: zone, for: self)
    }
}
