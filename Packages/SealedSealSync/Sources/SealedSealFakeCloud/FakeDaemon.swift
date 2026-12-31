import Foundation
import SealedSealSync
import Synchronization

/// The part of the system that goes on with uploads after the app was closed. It outlives the devices made with it, like a
/// daemon outlives the process of the app. Its calls are among those of the cloud.
public final class FakeDaemon: Sendable {
    private struct Operation {
        var progress: [String: Double] = [:]
        var results: [String: Result<Void, CloudError>] = [:]
        /// Set at the end.
        var answer: UploadAnswer?
        var task: Task<Void, Never>?
    }

    private let cloud: FakeCloud
    /// The network and the account the daemon uses.
    public let connection: FakeDevice
    private let operations = Mutex<[String: Operation]>([:])

    public init(_ cloud: FakeCloud) async {
        self.cloud = cloud
        connection = await cloud.device()
    }

    /// Identifiers of the operations the daemon knows.
    public var known: Set<String> { operations.withLock { Set($0.keys) } }
    public var isIdle: Bool { operations.withLock { $0.values.allSatisfy { $0.answer != nil } } }

    /// A day has passed, or the phone was restarted.
    public func forgetEverything() {
        let forgotten = operations.withLock { operations in
            defer { operations = [:] }
            return operations.values.compactMap(\.task)
        }
        for task in forgotten { task.cancel() }
    }

    fileprivate func start(_ id: String, _ chunks: [ChunkFile]) {
        operations.withLock { $0[id] = Operation() }
        let task = Task {
            for chunk in chunks {
                let result: Result<Void, CloudError>
                do {
                    try await cloud.saveChunk(
                        chunk.file, name: chunk.name,
                        progress: { part in
                            self.operations.withLock { $0[id]?.progress[chunk.name] = part }
                        }, for: connection)
                    result = .success(())
                } catch {
                    result = .failure(error as? CloudError ?? .cancelled)
                }
                operations.withLock { $0[id]?.results[chunk.name] = result }
            }
            operations.withLock {
                guard let operation = $0[id], operation.answer == nil else { return }
                $0[id]?.answer = UploadAnswer(results: operation.results, error: nil)
            }
        }
        operations.withLock { $0[id]?.task = task }
    }

    fileprivate func cancel(_ id: String) {
        let task = operations.withLock { operations in
            guard let operation = operations[id], operation.answer == nil else { return nil as Task<Void, Never>? }
            operations[id]?.answer = UploadAnswer(results: operation.results, error: .cancelled)
            return operation.task
        }
        task?.cancel()
    }

    /// The saved progress first, then what comes. An answer that was handed over is forgotten.
    fileprivate func wait(
        for id: String, by device: FakeDevice, progress: @Sendable (String, Double) -> Void
    ) async throws -> UploadAnswer? {
        while true {
            if device.isClosed { throw CancellationError() }
            if Task.isCancelled {
                cancel(id)
                throw CancellationError()
            }
            guard let operation = operations.withLock({ $0[id] }) else { return nil }
            for (name, part) in operation.progress { progress(name, part) }
            if let answer = operation.answer {
                operations.withLock { $0[id] = nil }
                return answer
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
}

struct FakeBackgroundUploads: BackgroundUploads {
    let daemon: FakeDaemon
    let device: FakeDevice

    func send(
        _ chunks: [ChunkFile], willStart: @escaping @Sendable (String) async throws -> Void,
        progress: @escaping @Sendable (String, Double) -> Void
    ) async throws -> UploadAnswer {
        let id = UUID().uuidString
        try await willStart(id)
        if device.isClosed { throw CancellationError() }
        try Task.checkCancellation()
        daemon.start(id, chunks)
        guard let answer = try await daemon.wait(for: id, by: device, progress: progress) else {
            throw CancellationError()
        }
        return answer
    }

    func attach(
        to operation: String, progress: @escaping @Sendable (String, Double) -> Void
    ) async throws -> UploadAnswer? {
        try await daemon.wait(for: operation, by: device, progress: progress)
    }

    func cancel(_ operation: String) { if !device.isClosed { daemon.cancel(operation) } }
}

extension CloudError {
    fileprivate static let cancelled = CloudError.other(code: 20)
}
