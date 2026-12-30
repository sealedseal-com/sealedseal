import Foundation
import SealedSealCore
import SealedSealStorage
import Synchronization
import UniformTypeIdentifiers

/// One file another app shares. The file itself comes only when it is asked for, and it may take long.
public protocol SharedItem: Sendable {
    /// What the other app calls it, before it is delivered.
    var name: String? { get }
    var isSupported: Bool { get }
    /// The usual one of the type, `nil` when the vault does not accept it. For names that come without one.
    var fileExtension: String? { get }
    /// Asks for the file and runs `body` with it. The file may be a copy that the system deletes when `body` ends, so it
    /// must be read only there. `progress` gets the delivered part from 0 to 1, `nil` when it is not known, on any thread.
    ///
    /// A cancellation ends the waiting for the file at once. When `body` already runs, it is cancelled and awaited.
    func withFile(
        progress: @escaping @Sendable (Double?) -> Void, _ body: @escaping @Sendable (URL) async throws -> Void
    ) async throws
}

extension SharedItem {
    /// The name for the vault: the one the sheet shows, with an extension that says what was really delivered.
    func savedName(delivered: URL) -> String {
        let original = delivered.lastPathComponent
        let isKnown = CatalogCipher.kind(forFilename: original) != nil
        guard let known = isKnown ? delivered.pathExtension : fileExtension else { return name ?? original }
        let fallback = isKnown ? original : "\(original).\(known)"
        // The system has already made a valid name of such a one.
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty,
            !name.unicodeScalars.contains(where: { $0 == "/" || $0 == "\0" })
        else { return fallback }
        let own = (name as NSString).pathExtension
        let isSameType = UTType(filenameExtension: own) == UTType(filenameExtension: known)
        let isAccepted = CatalogCipher.kind(forFilename: name) != nil
        if isSameType && isAccepted { return name }
        // Only an extension is replaced, not a part of the name after a dot.
        let base = isSameType || isAccepted ? (name as NSString).deletingPathExtension : name
        let whole = "\(base).\(known)"
        return whole.utf8.count <= 255 ? whole : fallback
    }
}

/// The permission to read a file in place, separated for the tests.
struct ScopedAccess: Sendable {
    var start: @Sendable (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }
    var stop: @Sendable (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
}

/// A file from the share sheet.
public struct ProvidedItem: SharedItem {
    /// The types the vault accepts.
    static let types: [UTType] = [.jpeg, .heic, .mpeg4Movie, .quickTimeMovie, .pdf, .plainText]

    /// It may be used from any thread, but is not marked so.
    private nonisolated(unsafe) let provider: NSItemProvider
    /// The first one is the closest to the original.
    private let type: UTType?
    private let access: ScopedAccess

    public init(_ provider: NSItemProvider) { self.init(provider, access: ScopedAccess()) }

    init(_ provider: NSItemProvider, access: ScopedAccess) {
        self.provider = provider
        self.access = access
        type = provider.registeredContentTypes.first { type in Self.types.contains { type.conforms(to: $0) } }
    }

    public var name: String? { provider.suggestedName }
    public var isSupported: Bool { type != nil }
    public var fileExtension: String? {
        guard let type else { return nil }
        // A more general type has it when this one has none, as the text in UTF-8.
        let found =
            type.preferredFilenameExtension
            ?? Self.types.first { type.conforms(to: $0) }?.preferredFilenameExtension
        return found.flatMap { CatalogCipher.kind(forFilename: "a.\($0)") == nil ? nil : $0 }
    }

    public func withFile(
        progress: @escaping @Sendable (Double?) -> Void, _ body: @escaping @Sendable (URL) async throws -> Void
    ) async throws {
        guard let type else { throw StorageError.unsupportedType }
        let delivery = Delivery(access: access, body)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard delivery.begin(continuation) else { return }
                // In place when the other app allows it. Otherwise the system makes a copy, which only it handles.
                let loading = provider.loadInPlaceFileRepresentation(forTypeIdentifier: type.identifier) { url, _, _ in
                    delivery.deliver(url)
                }
                delivery.follow(loading, progress)
            }
        } onCancel: {
            delivery.cancel()
        }
    }
}

/// Connects the callback of the system, during which the file exists, with a task that reads it.
private final class Delivery: Sendable {
    private enum Phase {
        case new
        case waiting(CheckedContinuation<Void, any Error>)
        case reading(Task<Void, any Error>)
        case ended
    }

    private struct State {
        var phase = Phase.new
        var loading: Progress?
        var observation: NSKeyValueObservation?
    }

    private let access: ScopedAccess
    private let body: @Sendable (URL) async throws -> Void
    private let state = Mutex(State())

    init(access: ScopedAccess, _ body: @escaping @Sendable (URL) async throws -> Void) {
        self.access = access
        self.body = body
    }

    /// `false` when it was cancelled before.
    func begin(_ continuation: CheckedContinuation<Void, any Error>) -> Bool {
        let isNew = state.withLock {
            guard case .new = $0.phase else { return false }
            $0.phase = .waiting(continuation)
            return true
        }
        if !isNew { continuation.resume(throwing: CancellationError()) }
        return isNew
    }

    func follow(_ loading: Progress, _ report: @escaping @Sendable (Double?) -> Void) {
        let observation = loading.observe(\.fractionCompleted, options: .initial) { loading, _ in
            report(loading.isIndeterminate ? nil : loading.fractionCompleted)
        }
        let isWaiting = state.withLock {
            guard case .waiting = $0.phase else { return false }
            ($0.loading, $0.observation) = (loading, observation)
            return true
        }
        // It was delivered or cancelled meanwhile; ending a finished loading changes nothing.
        if !isWaiting { observation.invalidate() }
        if isEnded { loading.cancel() }
    }

    private var isEnded: Bool { state.withLock { if case .ended = $0.phase { true } else { false } } }

    /// Called by the system on its own thread. The file may disappear when this returns, so it waits for the reading.
    func deliver(_ url: URL?) {
        // Before the task exists, because it may start to read at once.
        let scoped = url.flatMap { access.start($0) ? $0 : nil }
        let started = state.withLock { state -> (CheckedContinuation<Void, any Error>, Task<Void, any Error>?)? in
            // After a cancellation nobody wants the file any more.
            guard case .waiting(let continuation) = state.phase else { return nil }
            state.observation?.invalidate()
            state.observation = nil
            guard let url else {
                state.phase = .ended
                return (continuation, nil)
            }
            let reading = Task { [body] in try await body(url) }
            state.phase = .reading(reading)
            return (continuation, reading)
        }
        guard let (continuation, reading) = started else {
            if let scoped { access.stop(scoped) }
            return
        }
        guard let reading else { return continuation.resume(throwing: StorageError.sourceUnreadable) }
        let end = DispatchSemaphore(value: 0)
        Task {
            _ = await reading.result
            end.signal()
        }
        end.wait()
        if let scoped { access.stop(scoped) }
        state.withLock { $0.phase = .ended }
        // It has ended, so this does not wait.
        Task { continuation.resume(with: await reading.result) }
    }

    func cancel() {
        let (continuation, reading, loading) = state.withLock { state in
            defer {
                state.observation?.invalidate()
                state.observation = nil
            }
            switch state.phase {
            case .new:
                state.phase = .ended
                return (CheckedContinuation<Void, any Error>?.none, Task<Void, any Error>?.none, state.loading)
            case .waiting(let continuation):
                state.phase = .ended
                return (continuation, nil, state.loading)
            case .reading(let reading): return (nil, reading, nil)
            case .ended: return (nil, nil, nil)
            }
        }
        loading?.cancel()
        reading?.cancel()
        continuation?.resume(throwing: CancellationError())
    }
}
