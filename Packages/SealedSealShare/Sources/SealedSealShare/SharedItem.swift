import Foundation
import SealedSealCore
import SealedSealStorage
import Synchronization
import UniformTypeIdentifiers

/// One file another app shares. The file itself comes only when it is asked for, and it may take long.
public protocol SharedItem: Sendable {
    /// What the other app calls it, before it is delivered.
    var name: String? { get }
    /// Not a link, a piece of text or a folder.
    var isFile: Bool { get }
    /// The usual one of the type, `nil` when it has none. For names that come without one.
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
    /// The name for the vault: the one the sheet shows, with an extension that says what was really delivered. When
    /// nothing of it can be used, it is the name of the delivered file.
    func savedName(delivered: URL) -> String {
        let original = delivered.lastPathComponent
        let own = delivered.pathExtension
        // An extension with a viewer goes first, the usual one of the type before a rare one of the file.
        let known = [own, fileExtension ?? ""].first(where: Self.hasViewer) ?? (own.isEmpty ? fileExtension : own)
        return [name, original].lazy.compactMap { $0.flatMap { acceptedName($0, extension: known) } }.first ?? original
    }

    private static func hasViewer(_ fileExtension: String) -> Bool {
        FileType(forFilename: "a.\(fileExtension)") != nil
    }

    /// Every name goes through here, so the vault accepts whatever this returns. `nil` when nothing is left of it.
    /// Without `known` the name keeps what it has.
    private func acceptedName(_ name: String, extension known: String?) -> String? {
        guard !name.unicodeScalars.contains(where: { $0 == "/" || $0 == "\0" }) else { return nil }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let known = known ?? (name as NSString).pathExtension
        // Not `pathExtension`, which finds none in a name that is only an extension.
        let dot = name.lastIndex(of: ".")
        let own = dot.map { String(name[name.index(after: $0)...]) } ?? ""
        let isSameType =
            own.lowercased() == known.lowercased()
            || UTType(filenameExtension: own) == UTType(filenameExtension: known)
        // Only an extension is replaced, not a part of the name after a dot.
        let base = if let dot, isSameType || Self.hasViewer(own) { name[..<dot] } else { name[...] }
        guard base.contains(where: { $0 != "." && !$0.isWhitespace }) else { return nil }

        let keepsOwn = isSameType && (Self.hasViewer(own) || !Self.hasViewer(known))
        let suffix = known.isEmpty ? "" : ".\(keepsOwn ? own : known)"
        // The limit of the vault is in bytes, but only whole characters are left out.
        var short = base.prefix(255)
        while !short.isEmpty, short.utf8.count + suffix.utf8.count > 255 { short.removeLast() }
        return short.isEmpty ? nil : short + suffix
    }
}

/// The permission to read a file in place, separated for the tests.
struct ScopedAccess: Sendable {
    var start: @Sendable (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }
    var stop: @Sendable (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
}

/// A file from the share sheet.
public struct ProvidedItem: SharedItem {
    /// It may be used from any thread, but is not marked so.
    private nonisolated(unsafe) let provider: NSItemProvider
    /// The first one is the closest to the original.
    private let type: UTType?
    private let access: ScopedAccess

    public init(_ provider: NSItemProvider) { self.init(provider, access: ScopedAccess()) }

    init(_ provider: NSItemProvider, access: ScopedAccess) {
        self.provider = provider
        self.access = access
        type = Self.fileType(of: provider.registeredContentTypes)
    }

    /// The type to ask for, `nil` when it is not a file. The activation rule in the `Info.plist` of the extension says
    /// the same.
    ///
    /// Apps register a link as a URL and a selected text as text in UTF-8, which is not the type of any file. A text in
    /// another type can be a file.
    static func fileType(of types: [UTType]) -> UTType? {
        let hasFileURL = types.contains(.fileURL)
        guard hasFileURL || !types.contains(.utf8PlainText) else { return nil }
        let isLink = !hasFileURL && types.contains { $0.conforms(to: .url) }
        let files = types.filter {
            $0.conforms(to: .data) && !$0.conforms(to: .url) && !(isLink && $0.conforms(to: .text))
        }
        // A type without an extension is often one that only the other app understands.
        return files.first { $0.preferredFilenameExtension != nil } ?? files.first ?? (hasFileURL ? .fileURL : nil)
    }

    public var name: String? { provider.suggestedName }
    public var isFile: Bool { type != nil }
    public var fileExtension: String? { type?.preferredFilenameExtension }

    public func withFile(
        progress: @escaping @Sendable (Double?) -> Void, _ body: @escaping @Sendable (URL) async throws -> Void
    ) async throws {
        guard let type else { throw StorageError.notARegularFile }
        let delivery = Delivery(access: access, body)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard delivery.begin(continuation) else { return }
                let loading =
                    if type == .fileURL {
                        // The content of this type would be the address, not the file.
                        provider.loadObject(ofClass: URL.self) { url, _ in delivery.deliver(url) }
                    } else {
                        // In place when the other app allows it. Otherwise the system makes a copy, which only it handles.
                        provider.loadInPlaceFileRepresentation(forTypeIdentifier: type.identifier) { url, _, _ in
                            delivery.deliver(url)
                        }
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
