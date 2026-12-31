import Foundation
import SealedSealCore
import Synchronization

public struct ImportProgress: Equatable, Sendable {
    public internal(set) var fileName: String
    public internal(set) var finishedFiles: Int
    public internal(set) var totalFiles: Int
    /// The finished part of the current file, from 0 to 1.
    public internal(set) var fraction: Double

    /// What is happening to the current file.
    var stage = Stage.waiting

    enum Stage: Equatable {
        case waiting
        /// The finished part from 0 to 1, `nil` if the system does not tell it.
        case downloading(Double?)
        case encrypting
    }

    /// The finished part of the whole import, from 0 to 1. Every file counts the same.
    public var overall: Double { (Double(finishedFiles) + fraction) / Double(max(totalFiles, 1)) }

    public var isDownloading: Bool { if case .downloading = stage { true } else { false } }

    /// What the progress bar shows: the download of the current file while it runs, otherwise the whole import.
    /// It is `nil` when it is not known.
    var shown: Double? { if case .downloading(let fraction) = stage { fraction } else { overall } }

    /// The steps may arrive late or out of order. Returns whether the file really moved forward: more of it is
    /// downloaded or sealed than before.
    @discardableResult mutating func advance(to step: ImportStep) -> Bool {
        let earlier = self
        switch (step, stage) {
        case (.encrypting(let part), _):
            stage = .encrypting
            fraction = min(max(fraction, part), 1)
        case (.downloading, .encrypting): break
        case (.downloading(let part), .downloading(let earlier)):
            stage = .downloading([part, earlier].compactMap(\.self).max().map { min($0, 1) })
        case (.downloading(let part), .waiting): stage = .downloading(part)
        }
        return fraction > earlier.fraction || isDownloadAhead(of: earlier.stage)
    }

    /// The start of the sealing ends a download, but says nothing about a file that was on the device from the start.
    private func isDownloadAhead(of earlier: Stage) -> Bool {
        switch (earlier, stage) {
        case (.waiting, .downloading(let part)): (part ?? 0) > 0
        case (.downloading(let earlier), .downloading(let part)): (part ?? 0) > (earlier ?? 0)
        case (.downloading(let earlier), .encrypting): (earlier ?? 0) < 1
        default: false
        }
    }

    mutating func finishFile() {
        finishedFiles += 1
        fraction = 0
        stage = .waiting
    }
}

public struct ImportFailure: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let fileName: String
    public let error: VaultError
}

/// What an import did. Only the files in `originals` are safely in the vault.
public struct ImportOutcome: Sendable {
    public internal(set) var originals: [ImportedOriginal] = []
    public internal(set) var failures: [ImportFailure] = []
}

struct ImportJob {
    let source: URL
    let parent: FileID?
}

/// The file an item was imported from. It keeps the access to the file until the user decides about it.
public final class ImportedOriginal: Sendable {
    public let url: URL
    private let hasAccess: Bool
    private let state = Mutex<State?>(nil)

    private struct State: Equatable {
        let size: UInt64
        let modifiedAt: Date
        let fileNumber: UInt64
    }

    /// Create it before the import, which needs the access.
    init(url: URL) {
        self.url = url
        hasAccess = url.startAccessingSecurityScopedResource()
    }

    /// Call it when the import starts to read the file, so that a later change is noticed. Not sooner, because the
    /// download of a file from the cloud changes it too.
    func rememberState() {
        state.withLock { $0 = $0 ?? Self.state(of: url) }
    }

    deinit {
        if hasAccess { url.stopAccessingSecurityScopedResource() }
    }

    /// The file on disk is still the one that was imported.
    var isUnchanged: Bool {
        guard let state = state.withLock({ $0 }) else { return false }
        return Self.state(of: url) == state
    }

    private static func state(of url: URL) -> State? {
        // Not `URL.resourceValues`, which may return cached values.
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)),
            let size = values[.size] as? UInt64, let modifiedAt = values[.modificationDate] as? Date,
            let fileNumber = values[.systemFileNumber] as? UInt64
        else { return nil }
        return State(size: size, modifiedAt: modifiedAt, fileNumber: fileNumber)
    }
}

extension VaultBrowser {
    /// Files can be added to a folder, not to the trash.
    public var canImport: Bool { location != .trash && !isLocked }

    /// Imports files one after another. When an import is already running, they are added to it.
    public func importFiles(_ sources: [URL], into parent: FileID?) async {
        guard !isLocked, !sources.isEmpty else { return }
        importQueue += sources.map { ImportJob(source: $0, parent: parent) }
        if importProgress != nil {
            importProgress?.totalFiles += sources.count
            return
        }
        importProgress = ImportProgress(fileName: "", finishedFiles: 0, totalFiles: sources.count, fraction: 0)
        isImportInterrupted = false
        // Strong on purpose: also after a lock the import must let go of its files before the app is suspended.
        let backgroundID = backgroundImport?.importDidStart(filesInUse: filesInUse) { self.interruptImport() }
        var outcome = ImportOutcome()
        while !importQueue.isEmpty {
            let job = importQueue.removeFirst()
            await run(job, outcome: &outcome)
            importProgress?.finishFile()
        }
        if let backgroundID { backgroundImport?.importDidEnd(backgroundID) }
        // First the end, so that the last call only starts the time of the lock again.
        importProgress = nil
        if !isLocked { onImportProgress() }
        // After a lock nobody can be asked, so the originals stay.
        guard !isLocked else {
            onUnreportedFiles(outcome.failures.count)
            return
        }
        if !outcome.originals.isEmpty || !outcome.failures.isEmpty {
            // The user may not have decided about an earlier import yet.
            let earlier = importOutcome ?? ImportOutcome()
            importOutcome = ImportOutcome(
                originals: earlier.originals + outcome.originals, failures: earlier.failures + outcome.failures)
        }
        await reload()
    }

    /// Files imported so far stay in the vault.
    public func cancelImport() {
        importQueue = []
        isCurrentFileCancelled = true
        currentImport?.cancel()
        onImportEnd()
    }

    /// Not while a cancelled or interrupted file still ends.
    var isImportRunning: Bool { importProgress != nil && !isCurrentFileCancelled && !isImportInterrupted }

    /// Ends the import like `cancelImport`, but the files that are not in the vault yet are reported to the user.
    func interruptImport() {
        // Nothing to report when the user has cancelled everything. Files may have been added after that.
        guard importProgress != nil, !isCurrentFileCancelled || !importQueue.isEmpty else { return }
        isImportInterrupted = true
        currentImport?.cancel()
        onImportEnd()
    }

    /// What a lock would hide from the user. A running import adds the rest when it ends.
    var unreportedFileCount: Int {
        var count = notImportedCount + (importOutcome?.failures.count ?? 0)
        if importProgress != nil, isImportInterrupted { count += importQueue.count }
        return count
    }

    /// Ends the question after an import; the originals stay where they are.
    public func keepOriginals() {
        importOutcome = nil
    }

    /// Moves the originals to the Trash of the Mac, except those that changed since the import.
    public func moveOriginalsToTrash() async {
        guard let originals = importOutcome?.originals else { return }
        importOutcome = nil
        let kept = await Self.trash(originals, with: trashOriginal)
        if kept > 0, !isLocked { problem = .originalsKept(count: kept) }
    }

    private func run(_ job: ImportJob, outcome: inout ImportOutcome) async {
        let name = job.source.lastPathComponent
        guard !isImportInterrupted else {
            outcome.failures.append(ImportFailure(fileName: name, error: .importInterrupted))
            return
        }
        importProgress?.fileName = name
        isCurrentFileCancelled = false
        let original = ImportedOriginal(url: job.source)
        let number = importProgress?.finishedFiles
        filesInUse.enter()
        // Not on the main actor, whose thread may be waiting for the end; see `BackgroundImport`.
        let task = Task { @concurrent [service, filesInUse, weak self] in
            defer { filesInUse.leave() }
            return try await service.importFile(at: job.source, into: job.parent) { step in
                if case .encrypting = step { original.rememberState() }
                Task { @MainActor in self?.advanceImport(ofFile: number, to: step) }
            }
        }
        currentImport = task
        defer { currentImport = nil }
        do {
            _ = try await task.value
            outcome.originals.append(original)
            // Also a file without any bytes.
            if !isLocked { onImportProgress() }
            contentDidMove()
        } catch is CancellationError {
            // The user knows about a file they have cancelled.
            if !isCurrentFileCancelled {
                outcome.failures.append(ImportFailure(fileName: name, error: .importInterrupted))
            }
        } catch VaultError.locked {
            // The vault may be locked before this browser knows about it.
            if !isCurrentFileCancelled {
                outcome.failures.append(ImportFailure(fileName: name, error: .importInterrupted))
            }
            report(VaultError.locked)
        } catch {
            outcome.failures.append(ImportFailure(fileName: name, error: VaultError(error)))
        }
    }

    /// Reports come from any thread and may arrive late or out of order.
    private func advanceImport(ofFile number: Int?, to step: ImportStep) {
        guard importProgress?.finishedFiles == number else { return }
        if importProgress?.advance(to: step) == true { onImportProgress() }
    }

    /// Runs outside the main actor. Returns how many files stayed.
    private nonisolated static func trash(
        _ originals: [ImportedOriginal], with trashOriginal: @Sendable (URL) throws -> Void
    ) async -> Int {
        var kept = 0
        for original in originals {
            guard original.isUnchanged else {
                kept += 1
                continue
            }
            do { try trashOriginal(original.url) } catch { kept += 1 }
        }
        return kept
    }
}
