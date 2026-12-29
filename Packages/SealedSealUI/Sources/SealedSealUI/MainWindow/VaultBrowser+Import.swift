import Foundation
import SealedSealCore

public struct ImportProgress: Equatable, Sendable {
    public internal(set) var fileName: String
    public internal(set) var finishedFiles: Int
    public internal(set) var totalFiles: Int
    /// The finished part of the current file, from 0 to 1.
    public internal(set) var fraction: Double

    /// The finished part of the whole import, from 0 to 1. Every file counts the same.
    public var overall: Double { (Double(finishedFiles) + fraction) / Double(max(totalFiles, 1)) }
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
    private let state: State?

    private struct State: Equatable {
        let size: UInt64
        let modifiedAt: Date
        let fileNumber: UInt64
    }

    /// Create it before the import, so that a later change of the file is noticed.
    init(url: URL) {
        self.url = url
        hasAccess = url.startAccessingSecurityScopedResource()
        state = Self.state(of: url)
    }

    deinit {
        if hasAccess { url.stopAccessingSecurityScopedResource() }
    }

    /// The file on disk is still the one that was imported.
    var isUnchanged: Bool { state != nil && Self.state(of: url) == state }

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
        var outcome = ImportOutcome()
        while !importQueue.isEmpty {
            let job = importQueue.removeFirst()
            await run(job, outcome: &outcome)
            importProgress?.finishedFiles += 1
            importProgress?.fraction = 0
        }
        // After a lock nobody can be asked, so the originals stay.
        guard !isLocked else { return }
        importProgress = nil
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
        currentImport?.cancel()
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
        importProgress?.fileName = name
        let original = ImportedOriginal(url: job.source)
        let number = importProgress?.finishedFiles
        let task = Task { [service, weak self] in
            try await service.importFile(at: job.source, into: job.parent) { fraction in
                Task { @MainActor in self?.advanceImport(ofFile: number, to: fraction) }
            }
        }
        currentImport = task
        defer { currentImport = nil }
        do {
            _ = try await task.value
            outcome.originals.append(original)
        } catch is CancellationError {
            return
        } catch VaultError.locked {
            report(VaultError.locked)
        } catch {
            let error = error as? VaultError ?? .storage(code: -1)
            outcome.failures.append(ImportFailure(fileName: name, error: error))
        }
    }

    /// Reports come from any thread and may arrive late or out of order.
    private func advanceImport(ofFile number: Int?, to fraction: Double) {
        guard let progress = importProgress, progress.finishedFiles == number else { return }
        importProgress?.fraction = min(max(progress.fraction, fraction), 1)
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
