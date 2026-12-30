import CloudKit
import CloudTransferKit

/// Everything lives in three zones of the private database, so deleting the zones deletes all the spike created.
/// Records are only fetched by name or as changes of a zone, so no index has to be set up in CloudKit Console.
struct CloudKitStore: CloudStore {
    private static let transferZone = CKRecordZone.ID(zoneName: "SpikeTransfer")
    private static let manifestID = CKRecord.ID(recordName: "manifest", zoneID: transferZone)
    private static let testSetID = CKRecord.ID(recordName: "test-set", zoneID: transferZone)
    private static let allZones = [transferZone] + RecordKind.allCases.map(zone)

    private let container: CKContainer

    /// `CKContainer` stops the app when the identifier is not in its entitlements. A build without a team has none.
    init?() {
        guard let identifier = Bundle.main.object(forInfoDictionaryKey: "CloudContainer") as? String,
            let team = Bundle.main.object(forInfoDictionaryKey: "SigningTeam") as? String, !team.isEmpty
        else { return nil }
        container = CKContainer(identifier: identifier)
    }

    // MARK: Setup and cleanup

    func accountStatus() async throws -> CKAccountStatus {
        do { return try await container.accountStatus() } catch { throw Self.storeError(error) }
    }

    /// Removes the previous upload, so that its chunks do not take up storage.
    func prepareUpload() async throws {
        try await deleteZones([Self.transferZone])
        try await createZones([Self.transferZone])
    }

    func prepareCatalog() async throws { try await createZones(RecordKind.allCases.map(Self.zone)) }

    func deleteEverything() async throws { try await deleteZones(Self.allZones) }

    private func createZones(_ zones: [CKRecordZone.ID]) async throws {
        try await call { database in
            let new = zones.map { CKRecordZone(zoneID: $0) }
            for result in try await database.modifyRecordZones(saving: new, deleting: []).saveResults.values {
                _ = try result.get()
            }
        }
    }

    private func deleteZones(_ zones: [CKRecordZone.ID]) async throws {
        for zone in zones {
            do {
                try await call { database in
                    let results = try await database.modifyRecordZones(saving: [], deleting: [zone]).deleteResults
                    for result in results.values { try result.get() }
                }
            } catch StoreError.missing {
                continue
            }
        }
    }

    // MARK: Transfer

    static let uploadFolder = FileManager.default.temporaryDirectory.appending(path: "CloudTransferUploads")

    /// An asset can be uploaded only from a file. The file holds made-up data and is deleted right after the save.
    func saveChunk(_ data: Data, name: String) async throws {
        let file = Self.uploadFolder.appending(path: name)
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try FileManager.default.createDirectory(at: Self.uploadFolder, withIntermediateDirectories: true)
            try data.write(to: file)
        } catch { throw StoreError.permanent("cannot write the chunk: \(error.localizedDescription)") }

        let record = CKRecord(recordType: "SpikeChunk", recordID: Self.chunkID(name))
        record["asset"] = CKAsset(fileURL: file)
        try await save([record])
    }

    func loadChunk(name: String) async throws -> Data {
        let record = try await load(Self.chunkID(name))
        guard let file = (record["asset"] as? CKAsset)?.fileURL else { throw StoreError.missing("asset of \(name)") }
        do { return try Data(contentsOf: file) } catch {
            // The system may clean the staging area at any time.
            throw StoreError.temporary("cannot read the asset: \(error.localizedDescription)")
        }
    }

    func saveManifest(_ plan: TransferPlan) async throws { try await saveJSON(plan, Self.manifestID) }

    /// The last completed upload.
    func loadManifest() async throws -> TransferPlan { try await loadJSON(Self.manifestID) }

    func saveTestSet(_ set: TestSet) async throws { try await saveJSON(set, Self.testSetID) }

    func loadTestSet() async throws -> TestSet { try await loadJSON(Self.testSetID) }

    private func saveJSON(_ value: some Encodable, _ id: CKRecord.ID) async throws {
        let record = CKRecord(recordType: "SpikeManifest", recordID: id)
        do { record["data"] = try JSONEncoder().encode(value) } catch { throw StoreError.permanent("\(error)") }
        try await save([record])
    }

    private func loadJSON<Value: Decodable>(_ id: CKRecord.ID) async throws -> Value {
        guard let data = try await load(id)["data"] as? Data,
            let value = try? JSONDecoder().decode(Value.self, from: data)
        else { throw StoreError.permanent("unreadable \(id.recordName)") }
        return value
    }

    // MARK: Catalog

    func saveRecords(_ records: [SmallRecord], kind: RecordKind) async throws {
        try await save(
            records.map { small in
                let id = CKRecord.ID(recordName: small.name, zoneID: Self.zone(kind))
                let record = CKRecord(recordType: "SpikeRecord", recordID: id)
                record["data"] = small.data
                return record
            })
    }

    func loadPage(kind: RecordKind, after cursor: Data?) async throws -> RecordPage {
        try await call { database in
            let token = try cursor.flatMap {
                try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0)
            }
            let changes = try await database.recordZoneChanges(inZoneWith: Self.zone(kind), since: token)
            let records = try changes.modificationResultsByID.values.map { result in
                let record = try result.get().record
                return SmallRecord(name: record.recordID.recordName, data: record["data"] as? Data ?? Data())
            }
            let next = try NSKeyedArchiver.archivedData(
                withRootObject: changes.changeToken, requiringSecureCoding: true)
            return RecordPage(records: records, cursor: next, hasMore: changes.moreComing)
        }
    }

    // MARK: Requests

    private static func zone(_ kind: RecordKind) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: "SpikeCatalog-\(kind.rawValue)")
    }

    private static func chunkID(_ name: String) -> CKRecord.ID { CKRecord.ID(recordName: name, zoneID: transferZone) }

    /// `allKeys` replaces an existing record, so repeating a save after a lost response or a restart is safe.
    private func save(_ records: [CKRecord]) async throws {
        try await call { database in
            let results = try await database.modifyRecords(saving: records, deleting: [], savePolicy: .allKeys)
            let errors = results.saveResults.values.compactMap { result -> (any Error)? in
                if case .failure(let error) = result { error } else { nil }
            }
            if let error = Self.mainError(errors) { throw error }
        }
    }

    private func load(_ id: CKRecord.ID) async throws -> CKRecord {
        try await call { database in
            guard let result = try await database.records(for: [id])[id] else {
                throw StoreError.missing(id.recordName)
            }
            return try result.get()
        }
    }

    private func call<Value: Sendable>(
        _ body: @escaping @Sendable (CKDatabase) async throws -> Value
    ) async throws -> Value {
        let configuration = CKOperation.Configuration()
        // The default quality of service is discretionary, the system could postpone the transfer.
        configuration.qualityOfService = .userInitiated
        // The default is 7 days; a stuck request should rather fail and be retried.
        configuration.timeoutIntervalForResource = 600
        do {
            return try await container.privateCloudDatabase.configuredWith(configuration: configuration) {
                try await body($0)
            }
        } catch { throw Self.storeError(error) }
    }

    // MARK: Errors

    /// In an atomic batch the other records fail only with `batchRequestFailed`, which says nothing about the cause.
    private static func mainError(_ errors: [any Error]) -> (any Error)? {
        errors.first { ($0 as? CKError)?.code != .batchRequestFailed } ?? errors.first
    }

    private static func storeError(_ error: any Error) -> any Error {
        if error is StoreError || error is CancellationError { return error }
        guard let error = error as? CKError else {
            let text = "\((error as NSError).domain) \((error as NSError).code): \(error.localizedDescription)"
            return error is URLError ? StoreError.network(text) : StoreError.temporary(text)
        }
        if error.code == .partialFailure, let inner = mainError(Array((error.partialErrorsByItemID ?? [:]).values)) {
            return storeError(inner)
        }
        let text = "CKError \(error.code.rawValue): \(error.localizedDescription)"
        switch error.code {
        case .operationCancelled:
            return Task.isCancelled ? CancellationError() : StoreError.temporary(text)
        case .quotaExceeded: return StoreError.storageFull(text)
        case .networkUnavailable, .networkFailure, .serverResponseLost: return StoreError.network(text)
        case .requestRateLimited, .zoneBusy, .serviceUnavailable:
            return StoreError.throttled(after: error.retryAfterSeconds, text)
        case .unknownItem, .zoneNotFound, .userDeletedZone: return StoreError.missing(text)
        case .internalError, .serverRejectedRequest, .batchRequestFailed, .partialFailure, .assetFileNotFound,
            .assetNotAvailable, .accountTemporarilyUnavailable:
            return StoreError.temporary(text)
        default:
            if let after = error.retryAfterSeconds { return StoreError.throttled(after: after, text) }
            return StoreError.permanent(text)
        }
    }
}
