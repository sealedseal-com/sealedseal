import CloudKit
import SealedSealStorage
import SealedSealSync
import Synchronization

/// The private database of the user in iCloud. The only code that talks to CloudKit; everything that can be decided
/// without it is in `CloudKitRecords` and `CloudKitErrors`.
public struct CloudKitDatabase: CloudDatabase {
    /// The key in `Info.plist` with the container; empty in a build without the entitlements for iCloud.
    static let containerKey = "CloudContainer"

    private let container: CKContainer

    /// `CKContainer` ends the app when the container is not in its entitlements, so prefer `init(bundle:)`.
    public init(containerIdentifier: String) {
        container = CKContainer(identifier: containerIdentifier)
    }

    /// `nil` when the app was built without a container; it then works without sync.
    public init?(bundle: Bundle) {
        guard let identifier = Self.containerIdentifier(in: bundle.infoDictionary) else { return nil }
        self.init(containerIdentifier: identifier)
    }

    static func containerIdentifier(in info: [String: Any]?) -> String? {
        guard let identifier = info?[containerKey] as? String, identifier.hasPrefix("iCloud.") else { return nil }
        return identifier
    }

    // MARK: Account and zones

    public func accountID() async throws -> String {
        try await sorted {
            switch try await container.accountStatus() {
            case .available: break
            case .noAccount, .restricted, .temporarilyUnavailable: throw CloudError.notSignedIn
            // Not the same as signed out, so nothing may be concluded from it.
            case .couldNotDetermine: throw CloudError(.internalError)
            @unknown default: throw CloudError(.internalError)
            }
            return try await container.userRecordID().recordName
        }
    }

    public func zoneIDs() async throws -> [CloudZone: Data] {
        // One request for each zone, so that it is always clear which one is missing.
        try await withThrowingTaskGroup(of: (CloudZone, Data?).self) { group in
            for zone in CloudZone.allCases { group.addTask { (zone, try await zoneIdentifier(of: zone)) } }
            var ids: [CloudZone: Data] = [:]
            for try await (zone, id) in group { ids[zone] = id }
            return ids
        }
    }

    private func zoneIdentifier(of zone: CloudZone) async throws -> Data? {
        let id = CloudKitRecords.recordID(CloudKitRecords.zoneName, in: zone)
        do {
            return try await request(.userInitiated) { database in
                guard let result = try await database.records(for: [id])[id] else {
                    throw CloudError(.internalError)
                }
                return try CloudKitRecords.zoneIdentifier(in: try result.get())
            }
        } catch CloudError.zoneMissing, CloudError.zoneDeletedByUser, CloudError.notFound {
            // `notFound` is a zone whose creation was interrupted; `createZones` completes it.
            return nil
        }
    }

    public func createZones(_ zones: Set<CloudZone>) async throws {
        guard !zones.isEmpty else { return }
        try await request(.userInitiated) { database in
            let new = zones.map { CKRecordZone(zoneID: CloudKitRecords.zoneID($0)) }
            // Saving a zone that exists changes nothing in it.
            for result in try await database.modifyRecordZones(saving: new, deleting: []).saveResults.values {
                _ = try result.get()
            }
        }
        for zone in zones {
            let result = try await save(
                [CloudKitRecords.zoneRecord(for: zone)], policy: .ifServerRecordUnchanged, quality: .userInitiated
            ).values.first
            // The identifier of an existing zone, perhaps just created by another device, stays.
            if case .failure(let error)? = result, error != CloudError(.serverRecordChanged) { throw error }
        }
    }

    // MARK: Notifications

    /// Only entries, because the upload of a file would otherwise send one for every chunk. The last change of a file is
    /// that of its entry.
    static func subscription() -> CKDatabaseSubscription {
        let subscription = CKDatabaseSubscription(subscriptionID: "entries")
        subscription.recordType = CloudKitRecords.entryType
        let info = CKSubscription.NotificationInfo()
        // Silent: without a text, a sound or a permission of the user.
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        return subscription
    }

    public func subscribe() async throws {
        let id = Self.subscription().subscriptionID
        do {
            try await request(.utility) { _ = try await $0.subscription(for: id) }
        } catch CloudError.notFound {
            try await request(.utility) { _ = try await $0.save(Self.subscription()) }
        }
    }

    // MARK: Records

    public func changes(in zone: CloudZone, since token: Data?) async throws -> CloudPage {
        guard zone != .chunks else { throw CloudError(.invalidArguments) }
        let start = try token.map(CloudKitRecords.token)
        return try await request(Self.quality(of: zone)) { database in
            let changes = try await database.recordZoneChanges(
                inZoneWith: CloudKitRecords.zoneID(zone), since: start)
            // An error of one record is thrown, because the token would skip it for good.
            let records = try changes.modificationResultsByID.filter { $0.key.recordName != CloudKitRecords.zoneName }
                .map { try CloudKitRecords.cloudRecord($0.value.get().record) }
            return CloudPage(
                records: records,
                deletedNames: changes.deletions.map(\.recordID.recordName).filter { $0 != CloudKitRecords.zoneName },
                token: try CloudKitRecords.data(changes.changeToken),
                hasMore: changes.moreComing)
        }
    }

    public func save(
        _ records: [CloudRecord], in zone: CloudZone, policy: SavePolicy
    ) async throws -> [String: Result<Data, CloudError>] {
        let records = try CloudKitRecords.records(records, in: zone)
        guard !records.isEmpty else { return [:] }
        return try await save(
            records, policy: policy == .allKeys ? .allKeys : .ifServerRecordUnchanged, quality: Self.quality(of: zone))
    }

    private func save(
        _ records: [CKRecord], policy: CKModifyRecordsOperation.RecordSavePolicy, quality: QualityOfService
    ) async throws -> [String: Result<Data, CloudError>] {
        try await request(quality) { database in
            let results: [CKRecord.ID: Result<CKRecord, any Error>]
            do {
                results = try await database.modifyRecords(
                    saving: records, deleting: [], savePolicy: policy, atomically: true
                ).saveResults
            } catch {
                guard let single: [CKRecord.ID: Result<CKRecord, any Error>] = CloudKitResults.ofRecords(in: error)
                else { throw error }
                results = single
            }
            return try CloudKitResults.byName(
                results, for: records.map(\.recordID), CloudKitRecords.systemFields(of:))
        }
    }

    public func record(_ name: String, in zone: CloudZone) async throws -> CloudRecord? {
        guard zone != .chunks else { throw CloudError(.invalidArguments) }
        let id = CloudKitRecords.recordID(name, in: zone)
        do {
            return try await request(Self.quality(of: zone)) { database in
                guard let result = try await database.records(for: [id])[id] else { throw CloudError(.internalError) }
                return try CloudKitRecords.cloudRecord(result.get())
            }
        } catch CloudError.notFound {
            return nil
        }
    }

    public func existing(_ names: [String], in zone: CloudZone) async throws -> Set<String> {
        guard !names.isEmpty else { return [] }
        let ids = Set(names).map { CloudKitRecords.recordID($0, in: zone) }
        return try await request(Self.quality(of: zone)) { database in
            let found = try CloudKitResults.byName(await database.records(for: ids, desiredKeys: []), for: ids) { _ in }
            return Set(
                try found.compactMap { name, result in
                    switch result {
                    case .success: return name
                    case .failure(.notFound): return nil
                    case .failure(let error): throw error
                    }
                })
        }
    }

    public func delete(_ names: [String], in zone: CloudZone) async throws {
        var ids = Set(names).map { CloudKitRecords.recordID($0, in: zone) }
        while !ids.isEmpty {
            let batch = ids
            let results = try await request(Self.quality(of: zone)) { database in
                let results: [CKRecord.ID: Result<Void, any Error>]
                do {
                    results = try await database.modifyRecords(saving: [], deleting: batch, atomically: true)
                        .deleteResults
                } catch {
                    guard let single: [CKRecord.ID: Result<Void, any Error>] = CloudKitResults.ofRecords(in: error)
                    else { throw error }
                    results = single
                }
                return try CloudKitResults.byName(results, for: batch) { _ in }
            }
            ids = try CloudKitResults.leftToDelete(batch, after: results)
        }
    }

    // MARK: Chunks

    public func saveChunk(_ file: URL, name: String, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard file.isFileURL, FileManager.default.fileExists(atPath: file.path) else {
            throw CloudError(.assetFileNotFound)
        }
        let operation = CKModifyRecordsOperation(recordsToSave: [CloudKitRecords.chunk(file, name: name)])
        operation.savePolicy = .allKeys
        operation.perRecordProgressBlock = { _, value in progress(value) }
        try await run(operation, quality: .utility) { finish in
            // Only the result of the record itself is a confirmation.
            let saved = Mutex<Result<Void, any Error>>(.failure(CloudError(.internalError)))
            operation.perRecordSaveBlock = { _, result in saved.withLock { $0 = result.map { _ in } } }
            operation.modifyRecordsResultBlock = { result in finish(result.flatMap { saved.withLock { $0 } }) }
        }
    }

    public func loadChunk(_ name: String, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let operation = CKFetchRecordsOperation(recordIDs: [CloudKitRecords.recordID(name, in: .chunks)])
        operation.perRecordProgressBlock = { _, value in progress(value) }
        return try await run(operation, quality: .userInitiated) { finish in
            let loaded = Mutex<Result<URL, any Error>>(.failure(CloudError(.internalError)))
            operation.perRecordResultBlock = { _, result in
                let file = Result { try Self.keep(CloudKitRecords.chunkFile(in: result.get())) }
                loaded.withLock { $0 = file }
            }
            operation.fetchRecordsResultBlock = { result in
                let file = loaded.withLock { $0 }
                if case .failure = result, case .success(let file) = file {
                    try? FileManager.default.removeItem(at: file)
                }
                finish(result.flatMap { file })
            }
        }
    }

    /// A copy the system does not delete before the caller moves it away. On the same volume it takes no space.
    private static func keep(_ staged: URL) throws -> URL {
        let file = FileManager.default.temporaryDirectory.appending(path: "chunk-\(UUID().uuidString)")
        do {
            try FileManager.default.copyItem(at: staged, to: file)
        } catch {
            throw CloudError(.assetNotAvailable)
        }
        return file
    }

    // MARK: Requests

    /// The default quality of service is discretionary: the system may postpone the work and stops it in Low Power Mode.
    static func quality(of zone: CloudZone) -> QualityOfService { zone == .catalog ? .userInitiated : .utility }

    private static func configuration(_ quality: QualityOfService, timeout: Double) -> CKOperation.Configuration {
        let configuration = CKOperation.Configuration()
        configuration.qualityOfService = quality
        // The default is 7 days; a stuck request should rather fail and be retried.
        configuration.timeoutIntervalForResource = timeout
        return configuration
    }

    private func request<Value: Sendable>(
        _ quality: QualityOfService, _ body: @Sendable (CKDatabase) async throws -> Value
    ) async throws -> Value {
        try await sorted {
            try await container.privateCloudDatabase.configuredWith(
                configuration: Self.configuration(quality, timeout: 600), body: body)
        }
    }

    private func sorted<Value: Sendable>(_ body: () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        do { return try await body() } catch { throw CloudError.thrown(for: error) }
    }

    /// Runs an operation, because only operations report progress. `prepare` sets the blocks that end it.
    private func run<Value: Sendable>(
        _ operation: CKDatabaseOperation, quality: QualityOfService,
        prepare: (@escaping @Sendable (Result<Value, any Error>) -> Void) -> Void
    ) async throws -> Value {
        // A chunk of several MiB on a slow line needs more time than the other requests.
        operation.configuration = Self.configuration(quality, timeout: 3600)
        let isCancelled = Mutex(false)
        return try await sorted {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    prepare { continuation.resume(with: $0) }
                    // An operation cancelled before it is added might never call its blocks.
                    isCancelled.withLock {
                        if $0 {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            container.privateCloudDatabase.add(operation)
                        }
                    }
                }
            } onCancel: {
                isCancelled.withLock { $0 = true }
                operation.cancel()
            }
        }
    }
}
