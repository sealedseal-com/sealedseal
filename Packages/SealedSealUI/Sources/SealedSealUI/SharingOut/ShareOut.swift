import Foundation
import Observation
import SealedSealCore

/// Sharing files out of the vault on iPhone and iPad: the warning, the readable copies, the share sheet and the deletion
/// of the copies.
///
/// The copies are deleted
/// - at once when the sharing is cancelled or fails, and when the vault locks before a service was chosen in the sheet,
/// - `completionLimit` after the sheet reported success, because the other app may take the files over only then,
/// - at the latest `lockLimit` after a lock when a chosen service still works with them,
/// - always before the system suspends the app in the background,
/// - by `removeLeftovers` when the app ended meanwhile.
@MainActor @Observable
public final class ShareOut {
    enum Step {
        case asking([CatalogEntry])
        case preparing(Preparation)
        case sheet(Sheet)
    }

    struct Preparation: Equatable {
        let id: UUID
        let number: Int
        let total: Int
        private(set) var step = ExportStep.writing(0)

        init(id: UUID, number: Int, total: Int) {
            (self.id, self.number, self.total) = (id, number, total)
        }

        /// The steps may arrive late or out of order. Returns whether the file really moved forward: more of it is
        /// downloaded or written than before.
        mutating func advance(to next: ExportStep) -> Bool {
            let isAhead =
                switch (step, next) {
                case (.downloading(let earlier), .downloading(let part)), (.writing(let earlier), .writing(let part)):
                    part > earlier
                case (.downloading, .writing): true
                case (.writing(let earlier), .downloading(let part)):
                    // A download comes only before the writing.
                    earlier == 0 && part > 0
                }
            // The start of a download is shown, but nothing has moved yet.
            if isAhead || (step == .writing(0) && next == .downloading(0)) { step = next }
            return isAhead
        }
    }

    struct Sheet: Equatable {
        let id: UUID
        let files: [URL]
    }

    private struct Share {
        var preparation: Task<Void, Never>?
        /// A service chosen in the sheet has got the files.
        var isHandedOver = false
        /// The earliest one deletes the files, so a later one never makes their time longer.
        var deadlines: [Task<Void, Never>] = []
    }

    static let completionLimit = Duration.seconds(10)
    static let lockLimit = Duration.seconds(120)

    private(set) var step: Step? {
        didSet { if !isPreparing, case .preparing = oldValue { onPreparationEnd() } }
    }
    var isPreparing: Bool { if case .preparing = step { true } else { false } }
    /// Why the last sharing failed.
    var problem: VaultError?

    /// The button the sheet points to on iPad.
    @ObservationIgnored private(set) var anchor: ShareAnchor?
    /// Closes the shown sheet; set by whoever shows it.
    @ObservationIgnored var closeSheet: (_ animated: Bool) -> Void = { _ in }
    /// The vault turned out to be locked.
    @ObservationIgnored var onLocked: () -> Void = {}
    /// The preparation moved forward or ended, which holds off the lock for inactivity. It may lock the vault when the
    /// time is already over. Never called while the sheet is open.
    @ObservationIgnored var onProgress: () -> Void = {}
    /// The preparation ended in any way: the sheet can open, it failed, was cancelled or the vault locked.
    @ObservationIgnored var onPreparationEnd: () -> Void = {}
    /// Set when the app starts on iPhone and iPad.
    @ObservationIgnored var backgroundTime: (any BackgroundTime)?

    @ObservationIgnored private let service: any VaultService
    @ObservationIgnored private let copies: ReadableCopies
    @ObservationIgnored private let wait: @MainActor (Duration) async -> Void
    /// Everything that has files on the disk. More than one when a new sharing starts before the files of the last one
    /// are deleted.
    @ObservationIgnored private var shares: [UUID: Share] = [:]
    @ObservationIgnored private var isInBackground = false
    @ObservationIgnored private var isHoldingTime = false
    @ObservationIgnored private var closesSheetOnReturn = false

    init(service: any VaultService, copies: ReadableCopies, wait: (@MainActor (Duration) async -> Void)? = nil) {
        self.service = service
        self.copies = copies
        self.wait = wait ?? { try? await Task.sleep(for: $0, clock: .continuous) }
    }

    /// Call it when the app starts, before anything else.
    nonisolated public static func removeLeftovers() { ReadableCopies.standard.removeAll() }

    static func canShare(_ entries: [CatalogEntry]) -> Bool {
        !entries.isEmpty && entries.allSatisfy { $0.kind != .folder }
    }

    // MARK: Preparing

    /// Shows the warning. Nothing is written before `confirm`.
    func ask(_ entries: [CatalogEntry], from anchor: ShareAnchor? = nil) {
        guard step == nil, Self.canShare(entries) else { return }
        self.anchor = anchor
        step = .asking(entries)
    }

    /// Takes the files from the alert, which may already have closed. The task ends when the sheet can be shown.
    @discardableResult
    func confirm(_ entries: [CatalogEntry]) -> Task<Void, Never>? {
        switch step {
        case .preparing, .sheet: return nil
        case .asking, nil: break
        }
        let id = UUID()
        step = .preparing(Preparation(id: id, number: 1, total: entries.count))
        shares[id] = Share()
        let task = Task { await prepare(entries, as: id) }
        shares[id]?.preparation = task
        updateBackgroundTime()
        return task
    }

    func cancelAsking() {
        if case .asking = step { step = nil }
    }

    /// The Cancel button next to the progress.
    func cancelPreparation() {
        guard case .preparing(let preparation) = step else { return }
        remove(preparation.id)
        onProgress()
    }

    private func prepare(_ entries: [CatalogEntry], as id: UUID) async {
        do {
            try await checkFreeSpace(for: entries)
            var files: [URL] = []
            for (index, entry) in entries.enumerated() {
                // From here to the creation of the file nothing can delete the folder.
                guard shares[id] != nil else { return }
                step = .preparing(Preparation(id: id, number: index + 1, total: entries.count))
                let target = try copies.makeTarget(named: entry.name, number: index + 1, of: id)
                try await service.export(entry.id, to: target) { [weak self] step in
                    Task { @MainActor in self?.report(step, ofFile: index + 1, in: id) }
                }
                files.append(target)
                // Also a file without any report, and the end of the last one, from which the whole time runs.
                if shares[id] != nil { onProgress() }
            }
            guard shares[id] != nil else { return }
            step = .sheet(Sheet(id: id, files: files))
        } catch {
            // Cancelled or locked; the files are already deleted.
            guard shares[id] != nil else { return }
            let error = VaultError(error)
            // It may lock the vault, which deletes the files and leaves nothing to report.
            if error != .locked { onProgress() }
            guard shares[id] != nil else { return }
            remove(id)
            if error == .locked { onLocked() } else { problem = error }
        }
    }

    private func report(_ exportStep: ExportStep, ofFile number: Int, in id: UUID) {
        guard case .preparing(var preparation) = step, preparation.id == id, preparation.number == number else {
            return
        }
        let hasMoved = preparation.advance(to: exportStep)
        step = .preparing(preparation)
        if hasMoved { onProgress() }
    }

    /// Content that is not on this device needs the space twice: it is downloaded encrypted first.
    private func checkFreeSpace(for entries: [CatalogEntry]) async throws {
        var needed: Int64 = 0
        for entry in entries {
            let size = entry.layout?.plaintextLength ?? 0
            switch try await service.status(of: entry.id).state {
            case .onDevice, .onlyOnThisDevice, .uploading, .waitingForUpload, .waitingForWiFi, .finishing:
                needed += size
            case .inCloudOnly, .partial, .downloading, .notUploadedYet, .uploadingElsewhere, .missing:
                needed += 2 * size
            }
        }
        if let free = copies.freeBytes(), free < needed { throw VaultError.diskFull }
    }

    // MARK: The sheet

    /// The user has chosen a service and it asks for the files.
    func didHandOver(_ id: UUID) { shares[id]?.isHandedOver = true }

    /// What the sheet reports. It may come after a lock.
    func didFinish(_ id: UUID, isCompleted: Bool) {
        guard shares[id] != nil else { return }
        guard isCompleted else { return remove(id, animated: true) }
        leaveSheet(of: id, animated: true)
        setLimit(Self.completionLimit, for: id)
    }

    // MARK: Lock and background

    func vaultDidLock() {
        cancelAsking()
        problem = nil
        for (id, share) in shares {
            guard share.isHandedOver else {
                remove(id)
                continue
            }
            if share.deadlines.isEmpty { setLimit(Self.lockLimit, for: id) }
            // Closing the sheet could end the transfer. In the background the cover hides it.
            if isInBackground { closesSheetOnReturn = true } else { leaveSheet(of: id, animated: false) }
        }
    }

    func sceneChanged(to state: SceneState) {
        isInBackground = state == .background
        if !isInBackground, closesSheetOnReturn {
            closesSheetOnReturn = false
            if case .sheet(let sheet) = step { leaveSheet(of: sheet.id, animated: false) }
        }
        updateBackgroundTime()
    }

    private func updateBackgroundTime() {
        let needsTime = isInBackground && !shares.isEmpty
        guard let backgroundTime, needsTime != isHoldingTime else { return }
        isHoldingTime = needsTime
        if needsTime {
            backgroundTime.begin { [weak self] in self?.expire() }
        } else {
            backgroundTime.end()
        }
    }

    /// The app may be suspended as soon as this returns, and then nothing would delete the files. Removing the last
    /// share gives the time back.
    private func expire() {
        guard isHoldingTime else { return }
        if case .preparing = step { problem = .exportFailed }
        for id in shares.keys { remove(id) }
    }

    // MARK: Deleting

    private func setLimit(_ limit: Duration, for id: UUID) {
        let deadline = Task { [weak self, wait] in
            await wait(limit)
            if !Task.isCancelled { self?.remove(id) }
        }
        shares[id]?.deadlines.append(deadline)
    }

    private func remove(_ id: UUID, animated: Bool = false) {
        guard let share = shares.removeValue(forKey: id) else { return }
        share.preparation?.cancel()
        for deadline in share.deadlines { deadline.cancel() }
        copies.remove(id)
        if case .preparing(let preparation) = step, preparation.id == id { step = nil }
        leaveSheet(of: id, animated: animated)
        updateBackgroundTime()
    }

    private func leaveSheet(of id: UUID, animated: Bool) {
        guard case .sheet(let sheet) = step, sheet.id == id else { return }
        step = nil
        closeSheet(animated)
        closeSheet = { _ in }
    }
}
