import CloudKit
import SealedSealSync
import Synchronization

/// Operations of this process, so that they are cancelled for certain.
final class RunningUploads: Sendable {
    private let operations = Mutex<[String: CKModifyRecordsOperation]>([:])

    func add(_ operation: CKModifyRecordsOperation) { operations.withLock { $0[operation.operationID] = operation } }
    func remove(_ id: String) { operations.withLock { _ = $0.removeValue(forKey: id) } }
    func operation(_ id: String) -> CKModifyRecordsOperation? { operations.withLock { $0[id] } }
}

/// Uploads as long-lived operations, see the header `CKOperation.h`. The daemon of the system runs them, so they go on
/// while the app is suspended or closed.
extension CloudKitDatabase: BackgroundUploads {
    #if os(iOS)
    public var backgroundUploads: (any BackgroundUploads)? { self }
    #endif

    static func uploadOperation(_ chunks: [ChunkFile], allowsCellular: Bool) -> CKModifyRecordsOperation {
        let operation = CKModifyRecordsOperation(
            recordsToSave: chunks.map { CloudKitRecords.chunk($0.file, name: $0.name) })
        operation.savePolicy = .allKeys
        // One wrong chunk must not take the others with it.
        operation.isAtomic = false
        // The default of the system: an operation may wait for a network for days.
        let configuration = configuration(timeout: 7 * 24 * 3600)
        configuration.isLongLived = true
        // The daemon keeps the rule also while the app does not run. A personal hotspot is Wi-Fi.
        configuration.allowsCellularAccess = allowsCellular
        operation.configuration = configuration
        operation.queuePriority = chunkPriority
        return operation
    }

    public func send(
        _ chunks: [ChunkFile], allowsCellular: Bool, willStart: @escaping @Sendable (String) async throws -> Void,
        progress: @escaping @Sendable (String, Double) -> Void
    ) async throws -> UploadAnswer {
        let operation = Self.uploadOperation(chunks, allowsCellular: allowsCellular)
        try await willStart(operation.operationID)
        return try await run(operation, progress)
    }

    /// Asks for the operation itself and not for the list of all, because the documentation does not agree on whether the
    /// list has those that are finished.
    public func attach(
        to operation: String, progress: @escaping @Sendable (String, Double) -> Void
    ) async throws -> UploadAnswer? {
        let found: CKOperation?
        do {
            found = try await sorted { try await container.longLivedOperation(for: operation) }
        } catch CloudError.notFound {
            return nil
        }
        guard let found = found as? CKModifyRecordsOperation else { return nil }
        return try await run(found, progress)
    }

    public func cancel(_ operation: String) {
        if let own = running.operation(operation) { return own.cancel() }
        Task { try? await container.longLivedOperation(for: operation)?.cancel() }
    }

    /// Starts the operation, or takes over the saved and the coming calls of one that already runs in the daemon.
    private func run(
        _ operation: CKModifyRecordsOperation, _ progress: @escaping @Sendable (String, Double) -> Void
    ) async throws -> UploadAnswer {
        let id: String = operation.operationID
        running.add(operation)
        defer { running.remove(id) }
        let answer: UploadAnswer = try await answer { finish in
            let results = Mutex<[String: Result<Void, CloudError>]>([:])
            operation.perRecordProgressBlock = { record, part in progress(record.recordID.recordName, part) }
            operation.perRecordSaveBlock = { id, result in
                let result = result.map { _ in }.mapError { CloudError(cloudKit: $0) }
                results.withLock { $0[id.recordName] = result }
            }
            operation.modifyRecordsResultBlock = { result in
                var error: CloudError?
                if case .failure(let reason) = result { error = CloudError(cloudKit: reason) }
                finish(.success(UploadAnswer(results: results.withLock { $0 }, error: error)))
            }
            // Only the database may run it; an operation started in another way ends the app.
            container.privateCloudDatabase.add(operation)
            return { operation.cancel() }
        }
        // Cancelled by the sync, not by the server.
        try Task.checkCancellation()
        return answer
    }
}
