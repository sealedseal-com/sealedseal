import CloudKit
import SealedSealSync

/// Sorts errors of CloudKit. Only codes are taken over: a description may contain the name of the container.
extension CloudError {
    init(_ code: CKError.Code) { self = .other(code: code.rawValue) }

    /// For a request about one thing. The error of a batch is the first one that says what is wrong.
    init(cloudKit error: any Error) {
        if let error = error as? CloudError {
            self = error
            return
        }
        // Not from CloudKit, so its code would mean something else.
        guard let error = error as? CKError else {
            self.init(.internalError)
            return
        }
        switch error.code {
        case .networkUnavailable, .networkFailure, .serverResponseLost: self = .offline
        case .requestRateLimited, .zoneBusy, .serviceUnavailable: self = .throttled(after: error.retryAfterSeconds)
        case .quotaExceeded: self = .storageFull
        case .limitExceeded: self = .tooLarge
        case .notAuthenticated: self = .notSignedIn
        case .accountTemporarilyUnavailable: self = .accountUnavailable
        case .changeTokenExpired: self = .tokenExpired
        case .zoneNotFound: self = .zoneMissing
        case .userDeletedZone: self = .zoneDeletedByUser
        case .unknownItem: self = .notFound
        case .serverRecordChanged:
            let current = error.serverRecord.flatMap { try? CloudKitRecords.cloudRecord($0) }
            self = current.map(CloudError.conflict) ?? CloudError(error.code)
        case .partialFailure:
            let inner = (error.partialErrorsByItemID ?? [:]).values.map { CloudError(cloudKit: $0) }
            self = inner.first { $0 != .refusedWithBatch } ?? inner.first ?? CloudError(error.code)
        default: self.init(error.code)
        }
    }

    /// Whether the error is about the whole request, although CloudKit reports it with a record.
    var concernsWholeRequest: Bool {
        switch self {
        case .offline, .stalled, .throttled, .storageFull, .tooLarge, .notSignedIn, .accountUnavailable, .tokenExpired,
            .zoneMissing, .zoneDeletedByUser:
            true
        case .conflict, .notFound, .other: false
        }
    }

    /// What a request throws: `CancellationError` only when its own task was cancelled.
    static func thrown(for error: any Error, isCancelled: Bool = Task.isCancelled) -> any Error {
        if error is CancellationError { return error }
        let sorted = CloudError(cloudKit: error)
        return isCancelled && sorted == CloudError(.operationCancelled) ? CancellationError() : sorted
    }
}

/// The results of a batch by the name of the record.
enum CloudKitResults {
    /// The errors of the single records when the request failed only because of them.
    static func ofRecords<Value>(
        in error: any Error
    ) -> [CKRecord.ID: Result<Value, any Error>]? {
        guard let error = error as? CKError, error.code == .partialFailure,
            let errors = error.partialErrorsByItemID
        else { return nil }
        var results: [CKRecord.ID: Result<Value, any Error>] = [:]
        for (id, error) in errors {
            if let id = id as? CKRecord.ID { results[id] = .failure(error) }
        }
        return results.isEmpty ? nil : results
    }

    /// Throws an error that concerns the whole request. A record without a result is not confirmed.
    static func byName<Value, Mapped>(
        _ results: [CKRecord.ID: Result<Value, any Error>], for ids: [CKRecord.ID], _ map: (Value) -> Mapped
    ) throws -> [String: Result<Mapped, CloudError>] {
        var byName: [String: Result<Mapped, CloudError>] = [:]
        for id in ids {
            switch results[id] {
            case .success(let value)?: byName[id.recordName] = .success(map(value))
            case .failure(let error)?:
                let sorted = CloudError(cloudKit: error)
                if sorted.concernsWholeRequest || sorted == CloudError(.operationCancelled) { throw sorted }
                byName[id.recordName] = .failure(sorted)
            case nil: byName[id.recordName] = .failure(CloudError(.internalError))
            }
        }
        return byName
    }

    /// What has to be deleted again without the records that are missing: one of them can refuse the whole batch.
    static func leftToDelete(
        _ ids: [CKRecord.ID], after results: [String: Result<Void, CloudError>]
    ) throws -> [CKRecord.ID] {
        var refused: [CKRecord.ID] = []
        for id in ids {
            switch results[id.recordName] {
            case .success?, .failure(.notFound)?: continue
            case .failure(.refusedWithBatch)?: refused.append(id)
            case .failure(let error)?: throw error
            case nil: throw CloudError(.internalError)
            }
        }
        // Without a missing record the same request would only fail again.
        guard refused.count < ids.count else { throw CloudError.refusedWithBatch }
        return refused
    }
}
