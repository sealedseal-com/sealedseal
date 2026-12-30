import Foundation
import Synchronization

/// Access to a source that a cloud service and other programs may work with, replaceable in tests.
protocol SourceAccess: Sendable {
    /// Whether the content is only in the cloud, so that reading it would download it. Downloads nothing.
    func isOnlyInCloud(_ source: URL) -> Bool
    /// Downloads the source if needed and returns once nobody else is changing it, which holds until `end`.
    ///
    /// It never blocks a thread of the caller and throws `CancellationError` soon after its task is cancelled.
    /// `onDownload` gets the finished part of the download from 0 to 1 on any thread, if the system knows it.
    func begin(_ source: URL, onDownload: @escaping @Sendable (Double) -> Void) async throws -> AccessedSource
}

struct AccessedSource: Sendable {
    /// Where the source is now; it may have been moved while waiting for it.
    let url: URL
    /// To be called exactly once, when the source is no longer read.
    let end: @Sendable () -> Void
}

/// A coordinated read, for which the system downloads the file and other programs save what they have not yet.
struct CoordinatedAccess: SourceAccess {
    func isOnlyInCloud(_ source: URL) -> Bool {
        var info = stat()
        return stat(source.path, &info) == 0 && info.st_flags & UInt32(SF_DATALESS) != 0
    }

    func begin(_ source: URL, onDownload: @escaping @Sendable (Double) -> Void) async throws -> AccessedSource {
        #if os(macOS)
        // Other systems do not tell the progress of a download.
        let observer = isOnlyInCloud(source) ? DownloadObserver(of: source, onChange: onDownload) : nil
        defer { observer?.stop() }
        #endif
        let request = CoordinatedRequest(access: self)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { request.start(source, $0) }
        } onCancel: {
            request.cancel()
        }
    }
}

/// One coordinated read. A thread of its own holds it until the end, never one of the cooperative pool.
private final class CoordinatedRequest: Sendable {
    private enum State {
        case new
        case waiting(CheckedContinuation<AccessedSource, any Error>)
        case finished
    }

    private let access: CoordinatedAccess
    private let state = Mutex(State.new)
    private let queue = OperationQueue()
    // Not marked as sendable, but `cancel` may be called from any thread; nothing else is called twice.
    private nonisolated(unsafe) let coordinator = NSFileCoordinator()

    init(access: CoordinatedAccess) {
        self.access = access
    }

    func start(_ source: URL, _ continuation: CheckedContinuation<AccessedSource, any Error>) {
        let isCancelled = state.withLock { state in
            if case .finished = state { return true }
            state = .waiting(continuation)
            return false
        }
        guard !isCancelled else { return continuation.resume(throwing: CancellationError()) }
        let intent = NSFileAccessIntent.readingIntent(with: source)
        coordinator.coordinate(with: [intent], queue: queue) { [self] error in
            do {
                if let error { throw error }
                try downloadByReading(intent.url)
            } catch {
                finish(.failure(error))
                return
            }
            let ended = DispatchSemaphore(value: 0)
            // The coordination lasts until this block returns.
            if finish(.success(AccessedSource(url: intent.url) { ended.signal() })) { ended.wait() }
        }
    }

    func cancel() {
        finish(.failure(CancellationError()))
        coordinator.cancel()
    }

    /// Only the first result counts. Returns whether this was the one.
    @discardableResult
    private func finish(_ result: Result<AccessedSource, any Error>) -> Bool {
        let continuation = state.withLock { state -> CheckedContinuation<AccessedSource, any Error>? in
            defer { state = .finished }
            if case .waiting(let continuation) = state { return continuation }
            return nil
        }
        continuation?.resume(with: result)
        return continuation != nil
    }

    private var isFinished: Bool {
        state.withLock { if case .finished = $0 { true } else { false } }
    }

    /// For a provider that leaves the file in the cloud even for a coordinated read. Nothing is kept.
    private func downloadByReading(_ url: URL) throws {
        guard access.isOnlyInCloud(url) else { return }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var isAtEnd = false
        while !isAtEnd, !isFinished, access.isOnlyInCloud(url) {
            isAtEnd = try autoreleasepool { try file.read(upToCount: 1 << 20)?.isEmpty ?? true }
        }
    }
}

#if os(macOS)
/// Follows the progress another process, such as a cloud service, publishes for a file. There may be none.
final class DownloadObserver: Sendable {
    private struct Observation: @unchecked Sendable {
        let value: NSKeyValueObservation
    }

    // An opaque token, which is only passed back.
    private nonisolated(unsafe) let subscriber: Any

    /// `onChange` gets the finished part from 0 to 1 on any thread.
    init(of file: URL, onChange: @escaping @Sendable (Double) -> Void) {
        subscriber = Progress.addSubscriber(forFileURL: file) { progress in
            let observation = Observation(
                value: progress.observe(\.fractionCompleted, options: .initial) { progress, _ in
                    if !progress.isIndeterminate { onChange(progress.fractionCompleted) }
                })
            return { observation.value.invalidate() }
        }
    }

    func stop() {
        Progress.removeSubscriber(subscriber)
    }
}
#endif
