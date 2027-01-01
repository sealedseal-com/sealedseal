import CloudKit
import Foundation
import SealedSealStorage
import SealedSealSync
import Testing

@testable import SealedSealCloudKit

/// Only what can be decided without the network. No test creates a `CKContainer`.
struct CloudKitMappingTests {
    struct ErrorRow: Sendable {
        let code: CKError.Code
        let expected: CloudError
    }

    @Test func notificationsAreSilentAndOnlyAboutEntries() {
        let subscription = CloudKitDatabase.subscription()
        #expect(subscription.recordType == "Entry")
        let info = subscription.notificationInfo
        #expect(info?.shouldSendContentAvailable == true)
        #expect(info?.alertBody == nil && info?.title == nil && info?.soundName == nil)
        #expect(info?.shouldBadge == false)
    }

    static let containerName = "iCloud.com.example.made-up"

    static let errorTable: [ErrorRow] = [
        ErrorRow(code: .networkUnavailable, expected: .offline),
        ErrorRow(code: .networkFailure, expected: .offline),
        ErrorRow(code: .serverResponseLost, expected: .offline),
        ErrorRow(code: .requestRateLimited, expected: .throttled(after: 40)),
        ErrorRow(code: .zoneBusy, expected: .throttled(after: 40)),
        ErrorRow(code: .serviceUnavailable, expected: .throttled(after: 40)),
        ErrorRow(code: .limitExceeded, expected: .tooLarge),
        ErrorRow(code: .quotaExceeded, expected: .storageFull),
        ErrorRow(code: .notAuthenticated, expected: .notSignedIn),
        ErrorRow(code: .accountTemporarilyUnavailable, expected: .accountUnavailable),
        ErrorRow(code: .changeTokenExpired, expected: .tokenExpired),
        ErrorRow(code: .zoneNotFound, expected: .zoneMissing),
        ErrorRow(code: .userDeletedZone, expected: .zoneDeletedByUser),
        ErrorRow(code: .unknownItem, expected: .notFound),
        ErrorRow(code: .batchRequestFailed, expected: .refusedWithBatch),
        ErrorRow(code: .internalError, expected: .other(code: 1)),
        ErrorRow(code: .permissionFailure, expected: .other(code: 10)),
        ErrorRow(code: .assetFileNotFound, expected: .other(code: 16)),
        // Without the record of the server there is nothing to merge with.
        ErrorRow(code: .serverRecordChanged, expected: .other(code: 14)),
    ]

    private static func error(_ code: CKError.Code, _ info: [String: Any] = [:]) -> any Error {
        let description = "Error in \(containerName)"
        return NSError(
            domain: CKErrorDomain, code: code.rawValue,
            userInfo: info.merging([NSLocalizedDescriptionKey: description]) { first, _ in first })
    }

    private static func entry(_ name: String, in zone: CloudZone = .catalog) -> CKRecord.ID {
        CloudKitRecords.recordID(name, in: zone)
    }

    private static func conflict(_ record: CloudRecord) throws -> any Error {
        let server = try #require(try CloudKitRecords.records([record], in: .catalog).first)
        return error(.serverRecordChanged, [CKRecordChangedErrorServerRecordKey: server])
    }

    // MARK: Errors

    @Test(arguments: errorTable) func errorsAreMapped(_ row: ErrorRow) {
        let error = Self.error(row.code, [CKErrorRetryAfterKey: 40.0])
        #expect(CloudError(cloudKit: error) == row.expected)
    }

    @Test func errorOfOneRecordIsFoundInPartialFailure() {
        let error = Self.error(
            .partialFailure,
            [
                CKPartialErrorsByItemIDKey: [
                    Self.entry("a"): Self.error(.batchRequestFailed), Self.entry("b"): Self.error(.quotaExceeded),
                ]
            ])
        #expect(CloudError(cloudKit: error) == .storageFull)
        #expect(CloudError(cloudKit: Self.error(.partialFailure)) == .other(code: 2))
    }

    @Test func partialFailureIsUnpacked() throws {
        let server = CloudRecord(name: "b", sealed: Data([1, 2]), content: 1)
        let ids = ["a", "b", "c"].map { Self.entry($0) }
        let error = Self.error(
            .partialFailure,
            [
                CKPartialErrorsByItemIDKey: [
                    ids[0]: Self.error(.batchRequestFailed), ids[1]: try Self.conflict(server),
                    ids[2]: Self.error(.batchRequestFailed),
                ]
            ])
        let results: [CKRecord.ID: Result<Int, any Error>] = try #require(CloudKitResults.ofRecords(in: error))
        let byName = try CloudKitResults.byName(results, for: ids) { $0 }

        #expect(byName["a"] == .failure(.refusedWithBatch))
        #expect(byName["c"] == .failure(.refusedWithBatch))
        guard case .failure(.conflict(let current))? = byName["b"] else {
            Issue.record("not a conflict")
            return
        }
        #expect(current.sealed == server.sealed)
        #expect(current.content == 1)
        #expect(current.systemFields != nil)
    }

    @Test(arguments: [CKError.Code.quotaExceeded, .limitExceeded, .zoneNotFound, .networkFailure])
    func errorOfWholeRequestIsThrown(_ code: CKError.Code) {
        let ids = ["a", "b"].map { Self.entry($0) }
        let results: [CKRecord.ID: Result<Int, any Error>] = [
            ids[0]: .failure(Self.error(.batchRequestFailed)), ids[1]: .failure(Self.error(code)),
        ]
        #expect(throws: CloudError(cloudKit: Self.error(code))) {
            try CloudKitResults.byName(results, for: ids) { $0 }
        }
    }

    @Test func recordWithoutResultIsNotConfirmed() throws {
        let results: [CKRecord.ID: Result<Int, any Error>] = [Self.entry("a"): .success(1)]
        let byName = try CloudKitResults.byName(results, for: [Self.entry("a"), Self.entry("b")]) { $0 }
        #expect(byName == ["a": .success(1), "b": .failure(.other(code: 1))])
    }

    @Test func onlyOwnCancellationIsCancellation() {
        let error = Self.error(.operationCancelled)
        #expect(CloudError.thrown(for: error, isCancelled: true) is CancellationError)
        #expect(CloudError.thrown(for: error, isCancelled: false) as? CloudError == .other(code: 20))
        #expect(CloudError.thrown(for: Self.error(.networkFailure), isCancelled: true) as? CloudError == .offline)
    }

    @Test func errorsDoNotContainContainerName() throws {
        var errors = Self.errorTable.map { CloudError(cloudKit: Self.error($0.code)) }
        errors.append(CloudError(cloudKit: try Self.conflict(CloudRecord(name: "a", sealed: Data([1])))))
        errors.append(CloudError(cloudKit: Self.error(.badContainer)))
        errors.append(
            CloudError(
                cloudKit: NSError(
                    domain: NSCocoaErrorDomain, code: 4, userInfo: [NSLocalizedDescriptionKey: Self.containerName])))
        for error in errors {
            #expect(!String(reflecting: error).contains(Self.containerName))
            #expect(!error.localizedDescription.contains(Self.containerName))
        }
        #expect(errors.last == .other(code: 1))
    }

    // MARK: Deleting

    @Test func missingRecordsAreLeftOutOfNextDeletion() throws {
        let ids = ["a", "b", "c"].map { Self.entry($0, in: .chunks) }
        let refused: [String: Result<Void, CloudError>] = [
            "a": .failure(.refusedWithBatch), "b": .failure(.notFound), "c": .failure(.refusedWithBatch),
        ]
        #expect(try CloudKitResults.leftToDelete(ids, after: refused) == [ids[0], ids[2]])
        #expect(
            try CloudKitResults.leftToDelete(
                ids, after: ["a": .success(()), "b": .failure(.notFound), "c": .success(())]
            ).isEmpty)
        // Never the same request again, and never a success that was not confirmed.
        #expect(throws: CloudError.refusedWithBatch) {
            try CloudKitResults.leftToDelete([ids[0]], after: ["a": .failure(.refusedWithBatch)])
        }
        #expect(throws: CloudError.other(code: 10)) {
            try CloudKitResults.leftToDelete(ids, after: ["a": .success(()), "b": .failure(.other(code: 10))])
        }
        #expect(throws: CloudError.other(code: 1)) { try CloudKitResults.leftToDelete(ids, after: [:]) }
    }

    // MARK: Records

    @Test func recordsCarryOnlyAllowedFields() throws {
        let sealed = Data([1, 2, 3])
        let catalog = try CloudKitRecords.records(
            [CloudRecord(name: "vault", sealed: sealed), CloudRecord(name: "0a", sealed: sealed, content: 0)],
            in: .catalog)
        let thumbnail = try CloudKitRecords.records([CloudRecord(name: "0b", sealed: sealed)], in: .thumbnails)
        let chunk = CloudKitRecords.chunk(URL(filePath: "/dev/null"), name: "0b-0")
        let zone = CloudKitRecords.zoneRecord(for: .chunks)

        // Zone, type, name and the fields.
        let expected: [(CKRecord, [String])] = [
            (catalog[0], ["Catalog", "Vault", "vault", "header"]),
            (catalog[1], ["Catalog", "Entry", "0a", "content", "sealed"]),
            (thumbnail[0], ["Thumbnails", "Thumbnail", "0b", "sealed"]),
            (chunk, ["Chunks", "Chunk", "0b-0", "data"]),
            (zone, ["Chunks", "Zone", "zone", "id"]),
        ]
        for (record, description) in expected {
            let id = record.recordID
            #expect([id.zoneID.zoneName, record.recordType, id.recordName] + record.allKeys().sorted() == description)
        }
        #expect(catalog[0]["header"] as? Data == sealed)
        #expect(catalog[1]["content"] as? Int == 0)
        #expect(chunk["data"] is CKAsset)
    }

    @Test func zoneIdentifiersAreRandom() throws {
        let ids = try (0..<2).map { _ in
            try CloudKitRecords.zoneIdentifier(in: CloudKitRecords.zoneRecord(for: .catalog))
        }
        #expect(ids.allSatisfy { $0.count == 16 })
        #expect(ids[0] != ids[1])
    }

    @Test func systemFieldsRoundTrip() throws {
        let original = CloudRecord(name: "0a", sealed: Data([1, 2]), content: 1)
        let record = try #require(try CloudKitRecords.records([original], in: .catalog).first)
        let received = try CloudKitRecords.cloudRecord(record)
        #expect(received.name == "0a")
        #expect(received.sealed == original.sealed)
        #expect(received.content == 1)

        // The fields of a record hold no data, so the new ones have to be set.
        var changed = received
        changed.sealed = Data([3])
        let next = try #require(try CloudKitRecords.records([changed], in: .catalog).first)
        #expect(next.recordID == record.recordID)
        #expect(next.recordType == record.recordType)
        #expect(next["sealed"] as? Data == Data([3]))
    }

    @Test func wrongUseIsRefused() throws {
        let record = CloudRecord(name: "0a", sealed: Data([1]))
        var foreign = try CloudKitRecords.cloudRecord(
            try #require(try CloudKitRecords.records([record], in: .catalog).first))
        foreign.name = "0b"
        let damaged = CloudRecord(name: "0a", sealed: Data([1]), systemFields: Data([1, 2, 3]))
        let wrong: [([CloudRecord], CloudZone)] = [
            ([record, record], .catalog), ([record], .chunks), ([foreign], .catalog), ([damaged], .catalog),
            ([CloudRecord(name: "zone", sealed: Data([1]))], .catalog),
        ]
        for (records, zone) in wrong {
            #expect(throws: CloudError.other(code: 12)) { try CloudKitRecords.records(records, in: zone) }
        }
    }

    @Test func unknownRecordIsNotSkipped() {
        let unknown = CKRecord(recordType: "Later", recordID: Self.entry("0a"))
        let empty = CKRecord(recordType: "Entry", recordID: Self.entry("0a"))
        for record in [unknown, empty] {
            #expect(throws: CloudError.other(code: 18)) { try CloudKitRecords.cloudRecord(record) }
        }
    }

    @Test func unreadableTokenIsExpired() {
        #expect(throws: CloudError.tokenExpired) { try CloudKitRecords.token(Data([1, 2, 3])) }
    }

    // MARK: Container

    @Test func buildWithoutContainerHasNoDatabase() {
        for value in [nil, "", "$(CLOUD_CONTAINER)"] as [String?] {
            #expect(CloudKitDatabase.containerIdentifier(in: ["CloudContainer": value as Any]) == nil)
        }
        #expect(CloudKitDatabase.containerIdentifier(in: nil) == nil)
        #expect(CloudKitDatabase(bundle: Bundle(for: CKRecord.self)) == nil)
        #expect(CloudKitDatabase.containerIdentifier(in: ["CloudContainer": Self.containerName]) == Self.containerName)
    }

    @Test func requestsDoNotWaitForSystem() {
        let configuration = CloudKitDatabase.configuration(timeout: 600)
        #expect(configuration.qualityOfService == .userInitiated)
        #expect(configuration.timeoutIntervalForResource == 600)
        #expect(!configuration.isLongLived)
    }

    /// The daemon of the system goes on with it, and one wrong chunk does not refuse the others.
    @Test(arguments: [false, true]) func handedUploadOutlivesApp(allowsCellular: Bool) {
        let chunks = [
            ChunkFile(name: "a-0", file: URL(filePath: "/made-up/0")),
            ChunkFile(name: "a-1", file: URL(filePath: "/made-up/1")),
        ]
        let operation = CloudKitDatabase.uploadOperation(chunks, allowsCellular: allowsCellular)
        #expect(operation.configuration.allowsCellularAccess == allowsCellular)
        #expect(operation.configuration.isLongLived)
        #expect(operation.configuration.qualityOfService == .userInitiated)
        #expect(!operation.isAtomic && operation.savePolicy == .allKeys)
        #expect(operation.recordsToSave?.map(\.recordID.recordName) == ["a-0", "a-1"])
        #expect(operation.recordsToSave?.allSatisfy { $0.allKeys() == ["data"] } == true)
    }
}
