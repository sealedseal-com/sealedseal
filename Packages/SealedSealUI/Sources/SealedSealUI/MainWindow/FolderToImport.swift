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
    typealias Read = @Sendable (_ folder: URL, _ isCancelled: () -> Bool) throws -> [Item]

    static func list(_ folder: URL) async throws -> [Item] { try await list(folder, with: read) }

    /// A coordinated read, so that the service the folder belongs to can first download what is in it. It blocks no thread
    /// of the caller and ends soon after its task is cancelled, but never while the folder is still being read: the system
    /// ends an app that is suspended during a coordinated read.
    @concurrent static func list(_ folder: URL, with read: @escaping Read) async throws -> [Item] {
        let request = ListRequest(read: read)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { request.start(folder, $0) }
        } onCancel: {
            request.cancel()
        }
    }

    private static func read(_ folder: URL, isCancelled: () -> Bool) throws -> [Item] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        var problem: (any Error)?
        // One after another, so that a large folder can be left in the middle.
        let found = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: Array(keys), options: .skipsSubdirectoryDescendants
        ) { _, error in
            problem = error
            return false
        }
        guard let found else { throw VaultError.sourceUnreadable }
        var items: [Item] = []
        while !isCancelled(), let url = found.nextObject() as? URL {
            items.append(Item(url: url, kind: kind(of: try? url.resourceValues(forKeys: keys))))
        }
        if let problem { throw problem }
        if isCancelled() { throw CancellationError() }
        return items.sorted {
            $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
        }
    }

    /// When nothing is known about an item, its import says what is wrong with it.
    private static func kind(of values: URLResourceValues?) -> Item.Kind {
        if values?.isSymbolicLink == true { return .other }
        guard values?.isDirectory == true else { return .file }
        return values?.isPackage == true ? .other : .folder
    }

    fileprivate static func isOnlyInCloud(_ folder: URL) -> Bool {
        var info = stat()
        return stat(folder.path(percentEncoded: false), &info) == 0 && info.st_flags & UInt32(SF_DATALESS) != 0
    }
}

private final class ListRequest: Sendable {
    private struct State {
        var continuation: CheckedContinuation<[OutsideFolder.Item], any Error>?
        var isReading = false
        var isCancelled = false
    }

    private let read: OutsideFolder.Read
    private let state = Mutex(State())
    private let queue = OperationQueue()
    // Not marked as sendable, but `cancel` may be called from any thread; nothing else is called twice.
    private nonisolated(unsafe) let coordinator = NSFileCoordinator()

    init(read: @escaping OutsideFolder.Read) { self.read = read }

    func start(_ folder: URL, _ continuation: CheckedContinuation<[OutsideFolder.Item], any Error>) {
        let isCancelled = state.withLock { state in
            if !state.isCancelled { state.continuation = continuation }
            return state.isCancelled
        }
        guard !isCancelled else { return continuation.resume(throwing: CancellationError()) }
        let wasInCloud = OutsideFolder.isOnlyInCloud(folder)
        let intent = NSFileAccessIntent.readingIntent(with: folder)
        coordinator.coordinate(with: [intent], queue: queue) { [self] error in
            let canRead = state.withLock { state in
                state.isReading = !state.isCancelled
                return state.isReading
            }
            // Cancelled while it was waiting, so the task has its answer.
            guard canRead else { return }
            let result = Result {
                if let error { throw error }
                return try read(intent.url) { self.state.withLock { $0.isCancelled } }
            }.mapError { error -> any Error in
                if error is CancellationError { return error }
                // The error of the system contains the path.
                return wasInCloud ? VaultError.sourceDownloadFailed : .sourceUnreadable
            }
            finish(result)
        }
    }

    func cancel() {
        let isWaiting = state.withLock { state in
            state.isCancelled = true
            return !state.isReading
        }
        if isWaiting { finish(.failure(CancellationError())) }
        coordinator.cancel()
    }

    /// Only the first result counts.
    private func finish(_ result: Result<[OutsideFolder.Item], any Error>) {
        let continuation = state.withLock { state in
            defer { state.continuation = nil }
            return state.continuation
        }
        continuation?.resume(with: result)
    }
}
