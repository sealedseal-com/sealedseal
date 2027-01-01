import Foundation
import Synchronization

/// A file or a folder outside of the vault that waits for its import.
struct ImportNode: Sendable {
    enum Content: Sendable {
        case file
        /// A chosen folder that has not been read yet.
        case unreadFolder
        case folder([ImportNode])
        /// It is not imported, and the user is told why.
        case refused(VaultError)
    }

    let url: URL
    /// From the chosen folder down, because files in two folders often have the same name.
    let path: String
    let content: Content

    /// What is counted and reported: everything except the folders that have something in them.
    var leaves: [ImportNode] {
        guard case .folder(let children) = content, !children.isEmpty else { return [self] }
        return children.flatMap(\.leaves)
    }

    /// Reads the whole tree before anything is stored. A subfolder that cannot be read is only refused.
    static func reading(
        _ folder: URL, path: String, with list: OutsideFolder.List, didList: @Sendable () -> Void
    ) async throws -> ImportNode {
        try Task.checkCancellation()
        let items = try await list(folder)
        didList()
        var children: [ImportNode] = []
        for item in items {
            let path = "\(path)/\(item.url.lastPathComponent)"
            switch item.kind {
            case .file: children.append(ImportNode(url: item.url, path: path, content: .file))
            case .other:
                children.append(ImportNode(url: item.url, path: path, content: .refused(.notARegularFile)))
            case .folder:
                do {
                    children.append(try await reading(item.url, path: path, with: list, didList: didList))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    children.append(ImportNode(url: item.url, path: path, content: .refused(VaultError(error))))
                }
            }
        }
        return ImportNode(url: folder, path: path, content: .folder(children))
    }
}

/// Reads what is directly in a folder outside of the vault.
enum OutsideFolder {
    struct Item: Equatable, Sendable {
        enum Kind: Sendable {
            case file, folder
            /// A link, which could lead out of the chosen folder or around in a circle, or a document that is a folder in
            /// fact.
            case other
        }

        let url: URL
        let kind: Kind
    }

    typealias List = @Sendable (URL) async throws -> [Item]

    /// A coordinated read, so that the service the folder belongs to can first download what is in it. It blocks no thread
    /// of the caller and ends soon after its task is cancelled.
    @concurrent static func list(_ folder: URL) async throws -> [Item] {
        let request = ListRequest()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { request.start(folder, $0) }
        } onCancel: {
            request.cancel()
        }
    }

    fileprivate static func read(_ folder: URL) throws -> [Item] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { url in
                // When nothing is known about an item, its import says what is wrong with it.
                let values = try? url.resourceValues(forKeys: keys)
                if values?.isSymbolicLink == true { return Item(url: url, kind: .other) }
                guard values?.isDirectory == true else { return Item(url: url, kind: .file) }
                return Item(url: url, kind: values?.isPackage == true ? .other : .folder)
            }
    }

    fileprivate static func isOnlyInCloud(_ folder: URL) -> Bool {
        var info = stat()
        return stat(folder.path(percentEncoded: false), &info) == 0 && info.st_flags & UInt32(SF_DATALESS) != 0
    }
}

private final class ListRequest: Sendable {
    private enum State {
        case new
        case waiting(CheckedContinuation<[OutsideFolder.Item], any Error>)
        case finished
    }

    private let state = Mutex(State.new)
    private let queue = OperationQueue()
    // Not marked as sendable, but `cancel` may be called from any thread; nothing else is called twice.
    private nonisolated(unsafe) let coordinator = NSFileCoordinator()

    func start(_ folder: URL, _ continuation: CheckedContinuation<[OutsideFolder.Item], any Error>) {
        let isCancelled = state.withLock { state in
            if case .finished = state { return true }
            state = .waiting(continuation)
            return false
        }
        guard !isCancelled else { return continuation.resume(throwing: CancellationError()) }
        let wasInCloud = OutsideFolder.isOnlyInCloud(folder)
        let intent = NSFileAccessIntent.readingIntent(with: folder)
        coordinator.coordinate(with: [intent], queue: queue) { [self] error in
            do {
                if let error { throw error }
                finish(.success(try OutsideFolder.read(intent.url)))
            } catch {
                // The error of the system contains the path.
                finish(.failure(wasInCloud ? VaultError.sourceDownloadFailed : .sourceUnreadable))
            }
        }
    }

    func cancel() {
        finish(.failure(CancellationError()))
        coordinator.cancel()
    }

    /// Only the first result counts.
    private func finish(_ result: Result<[OutsideFolder.Item], any Error>) {
        let continuation = state.withLock { state -> CheckedContinuation<[OutsideFolder.Item], any Error>? in
            defer { state = .finished }
            if case .waiting(let continuation) = state { return continuation }
            return nil
        }
        continuation?.resume(with: result)
    }
}
