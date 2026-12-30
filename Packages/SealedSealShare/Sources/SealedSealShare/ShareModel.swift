import Foundation
import Observation
import SealedSealCore
import SealedSealKeychain
import SealedSealStorage

/// Saves the shared files for the vault, one after another, with one prompt for Face ID.
///
/// The key is in memory only from the prompt to the last file. The model never learns or changes anything about the state
/// of biometrics or the key: an extension sees another state than the app, so whatever happens, only the app decides.
@MainActor @Observable
public final class ShareModel {
    public enum Phase: Equatable, Sendable {
        case asking
        case saving
        /// `nil` when nothing stopped it; the files have their own results.
        case finished(StopReason?)
    }

    /// Why nothing more is saved.
    public enum StopReason: Equatable, Sendable, CaseIterable {
        case captured, noVault, biometricsOff, nothingSupported
        case promptCancelled, notRecognized, keyUnavailable
        case cancelled
        /// The system was going to suspend the extension.
        case expired

        /// The user may try it again in the same sheet.
        var isRepeatable: Bool { self == .promptCancelled || self == .notRecognized }
    }

    public struct File: Identifiable, Equatable, Sendable {
        public enum State: Equatable, Sendable {
            case waiting
            /// The part from 0 to 1, `nil` if not known.
            case delivering(Double?)
            case encrypting(Double)
            /// Whole, durable and ready for the app. Only this may be shown as saved.
            case saved
            case failed(FileProblem)
            case cancelled
        }

        public let id: Int
        public let name: String?
        public fileprivate(set) var state = State.waiting
    }

    public private(set) var phase = Phase.asking
    public private(set) var files: [File]

    private let items: [any SharedItem]
    private let container: URL?
    private let capture: any CaptureSource
    private let activity: any ExpiringActivity
    private let requestKey: @Sendable (UUID, String) -> any BiometricKeyRequest
    private var request: (any BiometricKeyRequest)?
    /// Has the key until it is closed.
    private(set) var writer: HandoffWriter?
    private var work: Task<Void, Never>?
    private var stopReason: StopReason?

    /// `container` is the one from `HandoffDescriptor`, `nil` when there is none.
    public init(
        items: [any SharedItem], container: URL?, capture: any CaptureSource, activity: any ExpiringActivity,
        requestKey: @escaping @Sendable (UUID, String) -> any BiometricKeyRequest = {
            VaultKeyReader().request(for: $0, reason: $1)
        }
    ) {
        self.items = items
        self.container = container
        self.capture = capture
        self.activity = activity
        self.requestKey = requestKey
        files = items.enumerated().map { File(id: $0, name: $1.name) }
        capture.observe { [weak self] in
            if self?.capture.isCaptured == true { self?.stop(.captured) }
        }
    }

    /// The sheet must not be closed before that, because the system may end the extension soon after it.
    public var isFinished: Bool { if case .finished = phase { true } else { false } }

    public var canRepeat: Bool { if case .finished(let reason?) = phase { reason.isRepeatable } else { false } }

    public var savedCount: Int { files.count { $0.state == .saved } }

    /// Call it when the sheet is on the screen, and again when `canRepeat`.
    public func start() {
        guard work == nil, !isFinished || canRepeat else { return }
        stopReason = nil
        for index in files.indices { files[index].state = .waiting }
        phase = .asking
        work = Task {
            let reason = await save()
            for index in files.indices where files[index].state == .waiting {
                files[index].state = .cancelled
            }
            work = nil
            if savedCount > 0 { HandoffSignal().send() }
            phase = .finished(stopReason ?? reason)
        }
    }

    public func cancel() { stop(.cancelled) }

    /// Returns when nothing runs and no lock is held.
    public func waitUntilFinished() async { await work?.value }

    /// Files saved before stay saved. The one that is not finished leaves nothing.
    private func stop(_ reason: StopReason) {
        guard let work, stopReason == nil else { return }
        stopReason = reason
        request?.cancel()
        writer?.close()
        work.cancel()
    }

    // MARK: Work

    private func save() async -> StopReason? {
        // It may be stopped before it starts, when there is no request to cancel yet.
        guard stopReason == nil else { return nil }
        guard !capture.isCaptured else { return .captured }
        guard let container, let vault = HandoffDescriptor.read(from: container) else { return .noVault }
        guard vault.isBiometricsOn else { return .biometricsOff }
        guard items.contains(where: \.isSupported) else { return .nothingSupported }

        let writer: HandoffWriter
        do {
            writer = HandoffWriter(
                container: container, vaultID: vault.vaultID, vaultKey: try await key(of: vault.vaultID))
        } catch {
            return switch error as? KeyStoreError {
            case .cancelled: .promptCancelled
            case .notRecognized: .notRecognized
            default: .keyUnavailable
            }
        }
        defer {
            writer.close()
            self.writer = nil
        }
        // Whatever the answer was, it came too late.
        guard stopReason == nil else { return nil }
        guard !capture.isCaptured else { return .captured }
        self.writer = writer
        phase = .saving
        activity.begin { [weak self] in
            // At once, the main thread may be busy.
            writer.close()
            Task { @MainActor in self?.stop(.expired) }
        }
        defer { activity.end() }
        for (index, item) in items.enumerated() {
            guard stopReason == nil else { break }
            files[index].state = await save(item, at: index, with: writer)
        }
        return nil
    }

    private func key(of vaultID: UUID) async throws -> VaultKey {
        let request = requestKey(vaultID, String(localized: .share("Save the shared files to the vault")))
        self.request = request
        defer { self.request = nil }
        return try await request.key()
    }

    private func save(_ item: any SharedItem, at index: Int, with writer: HandoffWriter) async -> File.State {
        guard item.isSupported else { return .failed(.unsupportedType) }
        files[index].state = .delivering(nil)
        let show: @Sendable (File.State) -> Void = { [weak self] state in
            Task { @MainActor in self?.show(state, at: index) }
        }
        do {
            try await item.withFile {
                show(.delivering($0))
            } _: { url in
                // Known only after the delivery.
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                try await writer.write(url, named: item.savedName(delivered: url)) {
                    show(.encrypting(min(Double($0) / Double(max(size, 1)), 1)))
                } phase: {
                    switch $0 {
                    case .downloading(let part): show(.delivering(part))
                    case .sealing: show(.encrypting(0))
                    }
                }
            }
            return .saved
        } catch {
            return stopReason != nil || error is CancellationError || error as? StorageError == .closed
                ? .cancelled : .failed(FileProblem(error))
        }
    }

    /// The reports come later than the result, and not always in order.
    private func show(_ state: File.State, at index: Int) {
        switch (files[index].state, state) {
        case (.delivering, .delivering), (.delivering, .encrypting): files[index].state = state
        case (.encrypting(let old), .encrypting(let new)) where new > old: files[index].state = state
        default: break
        }
    }
}
