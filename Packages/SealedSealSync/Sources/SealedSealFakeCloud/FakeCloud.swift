import Foundation
import SealedSealStorage
import SealedSealSync

/// iCloud in memory, shared by several devices, with failures prepared by the test.
///
/// It is written from the documentation of CloudKit, so a test that passes with it says nothing about the real one.
/// Where the documentation is silent, it does what is worse for the app: after an expired token it does not report
/// deleted records, and a token of a zone that was deleted is expired in the new one.
public actor FakeCloud {
    /// What happens to one call.
    public enum Failure: Sendable {
        /// The request does not reach the server.
        case before(CloudError)
        /// The server does its work, but the response is lost.
        case afterStoring(CloudError)
        /// The server refuses the record with this name, and so the whole request. A request without it is not affected.
        case refusing(String, CloudError)
    }

    public struct Call: Equatable, Sendable {
        public enum Operation: Sendable {
            case accountID, zoneIDs, createZones, changes, save, saveChunk, loadChunk, record, existing, delete
        }

        /// The order of the call among those of all devices, from 1.
        public let number: Int
        public let operation: Operation
        public let zone: CloudZone?
        public let names: [String]
    }

    public static let defaultAccount = "account"

    /// All calls of all devices, including those that failed.
    public private(set) var calls: [Call] = []

    private var accounts: [String: FakeAccount] = [:]
    private var failures: [Int: Failure] = [:]
    private var failure: (error: CloudError, choice: @Sendable (Call) -> Bool)?
    private var beforeCall: (@Sendable (Call) async -> Void)?
    private var duringTransfer: (@Sendable (Call, @Sendable (Double) -> Void) async throws -> Void)?
    private var afterCall: (@Sendable (Call) async -> Void)?
    private var limits = Limits()
    private let staging = StagingArea()

    /// Raised with every change, so it orders the changes and tells versions of a record apart.
    private var version = 0
    /// Raised to make all tokens expire.
    private var tokenGeneration = 0

    private struct Limits {
        var recordsPerRequest = 400
        var bytesPerRequest = 2_000_000
        var recordsPerPage = 400
    }

    public init() {}

    /// A new device; `nil` is a device without an account.
    public func device(account: String? = FakeCloud.defaultAccount, daemon: FakeDaemon? = nil) -> FakeDevice {
        FakeDevice(cloud: self, account: account, daemon: daemon)
    }

    // MARK: Control by the test

    /// Prepares a failure of one call by its number; the next one is `calls.count + 1`.
    public func fail(_ failure: Failure, at call: Int) { failures[call] = failure }

    /// The calls chosen by `choice` do not reach the server, until this is called again.
    public func setFailure(_ error: CloudError, where choice: @escaping @Sendable (Call) -> Bool) {
        failure = (error, choice)
    }

    /// Runs before each call takes effect. It can hold the call, look at the records or make other calls.
    public func setBeforeCall(_ action: (@Sendable (Call) async -> Void)?) { beforeCall = action }

    /// Runs while a chunk is on its way, before the server has all of it. It can report progress and stop in the middle.
    public func setDuringTransfer(_ action: (@Sendable (Call, @Sendable (Double) -> Void) async throws -> Void)?) {
        duringTransfer = action
    }

    /// Runs after a successful call, before the device gets the response. A cancellation does not lose it any more.
    public func setAfterCall(_ action: (@Sendable (Call) async -> Void)?) { afterCall = action }

    /// `nil` keeps the current value.
    public func setLimits(recordsPerRequest: Int? = nil, bytesPerRequest: Int? = nil, recordsPerPage: Int? = nil) {
        limits.recordsPerRequest = recordsPerRequest ?? limits.recordsPerRequest
        limits.bytesPerRequest = bytesPerRequest ?? limits.bytesPerRequest
        limits.recordsPerPage = recordsPerPage ?? limits.recordsPerPage
    }

    /// The size of the storage in bytes of sealed data; `nil` is no limit.
    public func setQuota(_ bytes: Int?, account: String = FakeCloud.defaultAccount) {
        accounts[account, default: FakeAccount()].quota = bytes
    }

    public func expireTokens() { tokenGeneration += 1 }

    /// A zone disappears, for example because another device deleted it.
    public func removeZone(_ zone: CloudZone, account: String = FakeCloud.defaultAccount) {
        accounts[account]?.zones[zone] = nil
    }

    /// The user removes the data of the app in the iCloud settings.
    public func removeAllData(account: String = FakeCloud.defaultAccount) {
        guard let zones = accounts[account]?.zones else { return }
        accounts[account]?.removedByUser.formUnion(zones.keys)
        accounts[account]?.zones = [:]
    }

    /// Everything stored in a zone, by name; not counted as a call.
    public func records(in zone: CloudZone, account: String = FakeCloud.defaultAccount) -> [String: CloudRecord] {
        guard let stored = accounts[account]?.zones[zone]?.records else { return [:] }
        return Dictionary(uniqueKeysWithValues: stored.map { ($0, $1.record(named: $0)) })
    }

    /// Quicker than `records` when only the names matter.
    public func names(in zone: CloudZone, account: String = FakeCloud.defaultAccount) -> Set<String> {
        Set(accounts[account]?.zones[zone]?.records.keys ?? [:].keys)
    }

    public func usedBytes(account: String = FakeCloud.defaultAccount) -> Int { accounts[account]?.usedBytes ?? 0 }

    // MARK: Calls of the devices

    private func perform<Value>(
        _ operation: Call.Operation, by device: FakeDevice, zone: CloudZone? = nil, names: [String] = [],
        progress: (@Sendable (Double) -> Void)? = nil,
        _ work: (inout FakeAccount, _ refused: (name: String, error: CloudError)?) throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        if device.isClosed { throw CancellationError() }
        let call = Call(number: calls.count + 1, operation: operation, zone: zone, names: names)
        calls.append(call)
        await beforeCall?(call)
        if let progress { try await duringTransfer?(call, progress) }
        try Task.checkCancellation()

        let failure = failures.removeValue(forKey: call.number)
        if device.isOffline { throw CloudError.offline }
        if case .before(let error) = failure { throw error }
        if let chosen = self.failure, chosen.choice(call) { throw chosen.error }
        guard let account = device.account else { throw CloudError.notSignedIn }

        var refused: (name: String, error: CloudError)?
        if case .refusing(let name, let error) = failure, names.contains(name) {
            // Only a save says which record is wrong.
            guard operation == .save else { throw error }
            refused = (name, error)
        }
        let result = Result { try work(&accounts[account, default: FakeAccount()], refused) }
        if case .afterStoring(let error) = failure { throw error }
        let value = try result.get()
        await afterCall?(call)
        return value
    }

    func accountID(for device: FakeDevice) async throws -> String {
        try await perform(.accountID, by: device) { _, _ in }
        guard let account = device.account else { throw CloudError.notSignedIn }
        return account
    }

    func zoneIDs(for device: FakeDevice) async throws -> [CloudZone: Data] {
        try await perform(.zoneIDs, by: device) { account, _ in account.zones.mapValues(\.id) }
    }

    func createZones(_ zones: Set<CloudZone>, for device: FakeDevice) async throws {
        try await perform(.createZones, by: device) { account, _ in
            for zone in zones where account.zones[zone] == nil {
                account.zones[zone] = FakeZone()
                account.removedByUser.remove(zone)
            }
        }
    }

    func changes(in zone: CloudZone, since token: Data?, for device: FakeDevice) async throws -> CloudPage {
        try await perform(.changes, by: device, zone: zone) { account, _ in
            guard zone != .chunks else { throw CloudError.invalidArguments }
            return try account.existingZone(zone).changes(
                since: token, limit: limits.recordsPerPage, version: version, generation: tokenGeneration)
        }
    }

    func save(
        _ records: [CloudRecord], in zone: CloudZone, policy: SavePolicy, for device: FakeDevice
    ) async throws -> [String: Result<Data, CloudError>] {
        try await perform(.save, by: device, zone: zone, names: records.map(\.name)) { account, refused in
            guard zone != .chunks, Set(records.map(\.name)).count == records.count else {
                throw CloudError.invalidArguments
            }
            guard records.count <= limits.recordsPerRequest,
                records.reduce(0, { $0 + $1.sealed.count }) <= limits.bytesPerRequest
            else { throw CloudError.tooLarge }

            let current = try account.existingZone(zone)
            var errors: [String: CloudError] = [:]
            for record in records {
                errors[record.name] = policy == .allKeys ? nil : current.reasonToRefuse(record)
            }
            if let refused { errors[refused.name] = refused.error }
            guard errors.isEmpty else {
                return Dictionary(
                    uniqueKeysWithValues: records.map { ($0.name, .failure(errors[$0.name] ?? .refusedWithBatch)) })
            }
            let fields = try account.store(records, in: zone, version: &version)
            return fields.mapValues { .success($0) }
        }
    }

    func saveChunk(
        _ file: URL, name: String, progress: @escaping @Sendable (Double) -> Void, for device: FakeDevice
    ) async throws {
        // Read before the call can be held, as if the data were already on their way.
        let content = try? Data(contentsOf: file)
        try await perform(.saveChunk, by: device, zone: .chunks, names: [name], progress: progress) { account, _ in
            guard let sealed = content else { throw CloudError.fileNotFound }
            progress(0.5)
            _ = try account.store([CloudRecord(name: name, sealed: sealed)], in: .chunks, version: &version)
            progress(1)
        }
    }

    func loadChunk(
        _ name: String, progress: @escaping @Sendable (Double) -> Void, for device: FakeDevice
    ) async throws -> URL {
        try await perform(.loadChunk, by: device, zone: .chunks, names: [name], progress: progress) { account, _ in
            guard let chunk = try account.existingZone(.chunks).records[name] else { throw CloudError.notFound }
            progress(0.5)
            let file = try staging.store(chunk.sealed)
            progress(1)
            return file
        }
    }

    func record(_ name: String, in zone: CloudZone, for device: FakeDevice) async throws -> CloudRecord? {
        try await perform(.record, by: device, zone: zone, names: [name]) { account, _ in
            guard zone != .chunks else { throw CloudError.invalidArguments }
            return try account.existingZone(zone).records[name]?.record(named: name)
        }
    }

    func existing(_ names: [String], in zone: CloudZone, for device: FakeDevice) async throws -> Set<String> {
        try await perform(.existing, by: device, zone: zone, names: names) { account, _ in
            guard names.count <= limits.recordsPerRequest else { throw CloudError.tooLarge }
            let records = try account.existingZone(zone).records
            return Set(names.filter { records[$0] != nil })
        }
    }

    func delete(_ names: [String], in zone: CloudZone, for device: FakeDevice) async throws {
        try await perform(.delete, by: device, zone: zone, names: names) { account, _ in
            guard names.count <= limits.recordsPerRequest else { throw CloudError.tooLarge }
            var changed = try account.existingZone(zone)
            for name in names where changed.records[name] != nil {
                version += 1
                changed.records[name] = nil
                changed.deleted[name] = version
            }
            account.zones[zone] = changed
        }
    }
}

/// Codes of `CKError` for wrong use of the database.
extension CloudError {
    static let invalidArguments = CloudError.other(code: 12)
    static let fileNotFound = CloudError.other(code: 16)
}

/// Temporary files with loaded chunks, removed together with the cloud.
private final class StagingArea: Sendable {
    private let directory = FileManager.default.testDirectory.appending(path: "FakeCloud-\(UUID().uuidString)")

    func store(_ sealed: Data) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: UUID().uuidString)
        try sealed.write(to: file)
        return file
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}
