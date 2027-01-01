import Foundation
import SealedSealCore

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

    mutating func finishFile(count: Int = 1) {
        finishedFiles += count
        fraction = 0
        stage = .waiting
    }
}

public struct ImportFailure: Identifiable, Equatable, Sendable {
    public let id = UUID()
    /// For a file in an imported folder the path from that folder.
    public let fileName: String
    public let error: VaultError
}

/// What an import did. Only `originals` and `photos` are safely in the vault.
public struct ImportOutcome: Sendable {
    public internal(set) var originals: [ImportedOriginal] = []
    var photos: [StoredPhoto] = []
    var photoDeletion = PhotoDeletion.asking
    public internal(set) var failures: [ImportFailure] = []
    /// The chosen folders that were read. Empty where originals are never moved to the Trash.
    var folders: [ImportedFolder] = []

    var importedCount: Int { originals.count + photos.count }
}

struct ImportJob {
    enum Source {
        case node(ImportNode)
        case photo(any PhotoToImport)
    }

    let source: Source
    let parent: FileID?
    /// The chosen folder it is in.
    var folder: ImportedOriginal?

    /// How many files it is counted as.
    var fileCount: Int {
        switch source {
        case .node(let node): node.leaves.count
        case .photo: 1
        }
    }
}

extension VaultBrowser {
    /// Files can be added to a folder, not to the trash.
    public var canImport: Bool { showsFolder && !isLocked }

    /// Imports files one after another. When an import is already running, they are added to it.
    public func importFiles(_ sources: [URL], into parent: FileID?) async {
        await importNodes(
            sources.map { ImportNode(url: $0, path: $0.lastPathComponent, content: .file) }, into: parent)
    }

    /// Imports folders with everything in them, in the same way and with the same structure and names.
    public func importFolders(_ sources: [URL], into parent: FileID?) async {
        await importNodes(
            sources.map { ImportNode(url: $0, path: $0.lastPathComponent, content: .unreadFolder) }, into: parent)
    }

    /// Imports files and folders together. Links and folders that look like files are treated as files.
    public func importItems(_ sources: [URL], into parent: FileID?) async {
        await importNodes(await OutsideFolder.nodes(for: sources), into: parent)
    }

    /// Imports photos and videos in the same way.
    func importPhotos(_ photos: [any PhotoToImport], into parent: FileID?) async {
        await run(photos.map { ImportJob(source: .photo($0), parent: parent) })
    }

    private func importNodes(_ nodes: [ImportNode], into parent: FileID?) async {
        await run(nodes.map { ImportJob(source: .node($0), parent: parent) })
    }

    private func run(_ jobs: [ImportJob]) async {
        guard !isLocked, !jobs.isEmpty else { return }
        backgroundHold?.keep(.importing)
        guard !isLocked else { return }
        importQueue += jobs
        if importProgress != nil {
            importProgress?.totalFiles += jobs.count
            return
        }
        importProgress = ImportProgress(fileName: "", finishedFiles: 0, totalFiles: jobs.count, fraction: 0)
        isImportInterrupted = false
        // Strong on purpose: also after a lock the import must let go of its files before the app is suspended.
        let backgroundID = backgroundImport?.importDidStart(filesInUse: filesInUse) { self.interruptImport() }
        var outcome = ImportOutcome()
        // More may be added at any time, also while a folder is checked.
        while true {
            if !importQueue.isEmpty {
                let job = importQueue.removeFirst()
                await run(job, outcome: &outcome)
            } else if !isLocked, let index = outcome.folders.firstIndex(where: { $0.state == .unchecked }) {
                outcome.folders[index].state = await check(outcome.folders[index])
            } else {
                break
            }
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
        if outcome.importedCount > 0 || !outcome.failures.isEmpty || !outcome.folders.isEmpty {
            // The user may not have decided about an earlier import yet.
            var all = importOutcome ?? ImportOutcome()
            all.originals += outcome.originals
            all.photos += outcome.photos
            all.failures += outcome.failures
            all.folders += outcome.folders
            importOutcome = all
        }
        await reload()
    }

    /// Files imported so far stay in the vault.
    public func cancelImport() {
        importQueue = []
        isCurrentFileCancelled = true
        cancelCurrentImport?()
        onImportEnd()
    }

    /// Not while a cancelled or interrupted file still ends.
    var isImportRunning: Bool { importProgress != nil && !isCurrentFileCancelled && !isImportInterrupted }

    /// Ends the import like `cancelImport`, but the files that are not in the vault yet are reported to the user.
    func interruptImport() {
        // Nothing to report when the user has cancelled everything. Files may have been added after that.
        guard importProgress != nil, !isCurrentFileCancelled || !importQueue.isEmpty else { return }
        isImportInterrupted = true
        cancelCurrentImport?()
        onImportEnd()
    }

    /// What a lock would hide from the user. A running import adds the rest when it ends.
    var unreportedFileCount: Int {
        var count = notImportedCount + (importOutcome?.failures.count ?? 0)
        if importProgress != nil, isImportInterrupted { count += importQueue.reduce(0) { $0 + $1.fileCount } }
        return count
    }

    /// Ends the question after an import; the originals stay where they are.
    public func keepOriginals() {
        photoCheck?.cancel()
        importOutcome = nil
    }

    /// Moves the originals to the Trash of the Mac, except those that changed since the import.
    public func moveOriginalsToTrash() async {
        guard let outcome = importOutcome else { return }
        importOutcome = nil
        let kept = await outcome.trashOriginals(with: trashOriginal, listingWith: listFolder)
        if kept > 0, !isLocked { problem = .originalsKept(count: kept) }
    }

    /// Whether the folder may be offered for the Trash. It is read again, because the import may have taken long.
    private func check(_ folder: ImportedFolder) async -> ImportedFolder.State {
        guard folder.isStoredWhole else { return .incomplete }
        // Neither this folder nor the next ones are read after the user has cancelled.
        guard !isCurrentFileCancelled else { return .cancelled }
        importProgress?.fileName = folder.original.url.lastPathComponent
        filesInUse.enter()
        let task = Task { @concurrent [listFolder, filesInUse, weak self] in
            defer { filesInUse.leave() }
            return await folder.isUnchanged(with: listFolder) {
                Task { @MainActor in if self?.isImportRunning == true { self?.onImportProgress() } }
            }
        }
        cancelCurrentImport = { task.cancel() }
        defer { cancelCurrentImport = nil }
        let isUnchanged = await task.value
        return isCurrentFileCancelled ? .cancelled : isUnchanged ? .complete : .changed
    }

    private func run(_ job: ImportJob, outcome: inout ImportOutcome) async {
        switch job.source {
        case .node(let node): await run(node, of: job, outcome: &outcome)
        case .photo(let photo): await importPhoto(photo, into: job.parent, outcome: &outcome)
        }
    }

    private func run(_ node: ImportNode, of job: ImportJob, outcome: inout ImportOutcome) async {
        guard !isImportInterrupted else { return fail(node, .importInterrupted, outcome: &outcome) }
        importProgress?.fileName = node.url.lastPathComponent
        isCurrentFileCancelled = false
        switch node.content {
        case .file:
            await importFile(node, of: job, outcome: &outcome)
            importProgress?.finishFile()
        case .unreadFolder: await readFolder(node, of: job, outcome: &outcome)
        case .folder(let children): await makeFolder(node, of: job, with: children, outcome: &outcome)
        case .refused(let error): fail(node, error, outcome: &outcome)
        }
    }

    /// Nothing of the node is imported, which is reported for every file in it.
    private func fail(_ node: ImportNode, _ error: VaultError, outcome: inout ImportOutcome) {
        let leaves = node.leaves
        outcome.failures += leaves.map { leaf in
            // What could not be imported anyway keeps its own reason.
            if case .refused(let reason) = leaf.content { return ImportFailure(fileName: leaf.path, error: reason) }
            return ImportFailure(fileName: leaf.path, error: error)
        }
        importProgress?.finishFile(count: leaves.count)
    }

    /// Puts the folder back into the queue with everything that is in it. Nothing is in the vault yet.
    private func readFolder(_ folderNode: ImportNode, of job: ImportJob, outcome: inout ImportOutcome) async {
        let folder = ImportedOriginal(url: folderNode.url)
        filesInUse.enter()
        let task = Task { @concurrent [listFolder, filesInUse, weak self] in
            defer { filesInUse.leave() }
            return try await ImportNode.reading(folder.url, path: folderNode.path, with: listFolder) {
                // Slow for a large folder in the cloud, so the vault must not lock meanwhile.
                Task { @MainActor in if self?.isImportRunning == true { self?.onImportProgress() } }
            }
        }
        cancelCurrentImport = { task.cancel() }
        defer { cancelCurrentImport = nil }
        do {
            let node = try await task.value
            guard !isCurrentFileCancelled else { throw CancellationError() }
            importProgress?.totalFiles += node.leaves.count - 1
            if offersTrash { outcome.folders.append(ImportedFolder(original: folder, tree: node)) }
            importQueue.insert(ImportJob(source: .node(node), parent: job.parent, folder: folder), at: 0)
        } catch is CancellationError {
            if isCurrentFileCancelled { return importProgress?.finishFile() ?? () }
            fail(folderNode, .importInterrupted, outcome: &outcome)
        } catch {
            fail(folderNode, VaultError(error), outcome: &outcome)
        }
    }

    private func makeFolder(
        _ node: ImportNode, of job: ImportJob, with children: [ImportNode], outcome: inout ImportOutcome
    ) async {
        do {
            let entry = try await service.createFolder(named: node.url.lastPathComponent, in: job.parent)
            if let index = outcome.index(of: job.folder) { outcome.folders[index].storedFolderCount += 1 }
            if !isLocked { onImportProgress() }
            let children = isCurrentFileCancelled ? [] : children
            importQueue.insert(
                contentsOf: children.map { ImportJob(source: .node($0), parent: entry.id, folder: job.folder) }, at: 0)
            if children.isEmpty { importProgress?.finishFile() }
        } catch VaultError.locked {
            fail(node, .importInterrupted, outcome: &outcome)
            report(VaultError.locked)
        } catch {
            fail(node, VaultError(error), outcome: &outcome)
        }
    }

    private func importFile(_ node: ImportNode, of job: ImportJob, outcome: inout ImportOutcome) async {
        let original = ImportedOriginal(url: node.url, in: job.folder)
        let entry = await store(named: node.path, outcome: &outcome) { [service] progress in
            try await service.importFile(at: node.url, into: job.parent) { step in
                if case .encrypting = step { original.rememberState() }
                progress(step)
            }
        }
        guard entry != nil else { return }
        outcome.originals.append(original)
        if let index = outcome.index(of: job.folder) { outcome.folders[index].storedFiles.append(original) }
    }

    private func importPhoto(_ photo: any PhotoToImport, into parent: FileID?, outcome: inout ImportOutcome) async {
        defer { importProgress?.finishFile() }
        guard !isImportInterrupted else {
            outcome.failures.append(ImportFailure(fileName: photo.name, error: .importInterrupted))
            return
        }
        importProgress?.fileName = photo.name
        isCurrentFileCancelled = false
        let entry = await store(named: photo.name, outcome: &outcome) { [service] progress in
            try await photo.store(in: service, folder: parent, progress: progress)
        }
        guard let entry else { return }
        outcome.photos.append(
            StoredPhoto(
                id: entry.id, name: entry.name, identifier: photo.identifier, isLivePhoto: photo.isLivePhoto))
    }

    private typealias Storing =
        @Sendable (_ progress: @escaping @Sendable (ImportStep) -> Void) async throws -> CatalogEntry

    /// Runs the import of one file and adds a failure to `outcome`. Returns the file once it is safely in the vault.
    private func store(
        named name: String, outcome: inout ImportOutcome, with storing: @escaping Storing
    ) async -> CatalogEntry? {
        let number = importProgress?.finishedFiles
        filesInUse.enter()
        // Not on the main actor, whose thread may be waiting for the end; see `BackgroundImport`.
        let task = Task { @concurrent [filesInUse, weak self] in
            defer { filesInUse.leave() }
            return try await storing { step in
                Task { @MainActor in self?.advanceImport(ofFile: number, to: step) }
            }
        }
        cancelCurrentImport = { task.cancel() }
        defer { cancelCurrentImport = nil }
        do {
            let entry = try await task.value
            // Also a file without any bytes.
            if !isLocked { onImportProgress() }
            contentDidMove()
            return entry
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
        return nil
    }

    /// Reports come from any thread and may arrive late or out of order.
    private func advanceImport(ofFile number: Int?, to step: ImportStep) {
        guard importProgress?.finishedFiles == number else { return }
        if importProgress?.advance(to: step) == true { onImportProgress() }
    }
}
