import Foundation
import Synchronization

/// The file an item was imported from, or a chosen folder. It keeps the access to it until the user decides about it.
public final class ImportedOriginal: Sendable {
    public let url: URL
    /// The chosen folder the file is in. The system gave the access only to that one.
    private let folder: ImportedOriginal?
    private let hasAccess: Bool
    private let state = Mutex<State?>(nil)

    private struct State: Equatable {
        let size: UInt64
        let modifiedAt: Date
        let fileNumber: UInt64
    }

    /// Create it before the import, which needs the access.
    init(url: URL, in folder: ImportedOriginal? = nil) {
        self.url = url
        self.folder = folder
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

    /// It was not chosen by itself, so it is never moved to the Trash by itself.
    var isInFolder: Bool { folder != nil }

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

/// A chosen folder and what is known about its import. Only a whole folder can be moved to the Trash.
struct ImportedFolder: Sendable {
    enum State: Sendable {
        case unchecked
        /// Everything in it is in the vault.
        case complete
        case incomplete
        /// Everything that was read is in the vault, but the folder is different now or could not be read again.
        case changed
        /// Everything that was read is in the vault, but the user cancelled before the folder was read again.
        case cancelled
    }

    let original: ImportedOriginal
    /// What was in it when it was read.
    let tree: ImportNode
    var storedFiles: [ImportedOriginal] = []
    /// Itself and the folders in it.
    var storedFolderCount = 0
    var state = State.unchecked

    /// Counts what was stored, so that nothing that was left out for any reason can be overlooked.
    var isStoredWhole: Bool { storedFiles.count + storedFolderCount == tree.contents.count }

    /// Reads the folder again. Nothing may be added, missing or different.
    func isUnchanged(with list: OutsideFolder.List, didList: @Sendable () -> Void = {}) async -> Bool {
        let now = try? await ImportNode.reading(original.url, path: tree.path, with: list, didList: didList)
        return now?.contents == tree.contents && storedFiles.allSatisfy(\.isUnchanged)
    }
}

extension ImportOutcome {
    func index(of folder: ImportedOriginal?) -> Int? {
        folders.firstIndex { $0.original === folder }
    }

    /// Something can be moved to the Trash: a file chosen by itself or a whole folder.
    var hasOriginalsToTrash: Bool {
        originals.contains { !$0.isInFolder } || folders.contains { $0.state == .complete }
    }

    /// Moves the originals to the Trash, except those that changed since the import. Returns how many stayed.
    @concurrent func trashOriginals(
        with trashOriginal: @Sendable (URL) throws -> Void, listingWith list: OutsideFolder.List
    ) async -> Int {
        var kept = 0
        var moved: [[String]] = []
        // What is in a moved folder is already in the Trash, also when it was chosen by itself as well.
        func isMoved(_ url: URL) -> Bool { moved.contains { url.pathComponents.starts(with: $0) } }

        let wholeFolders = folders.filter { $0.state == .complete }.map { ($0, $0.original.url) }
        for (folder, url) in wholeFolders.sorted(by: { $0.1.pathComponents.count < $1.1.pathComponents.count }) {
            guard !isMoved(url) else { continue }
            guard await folder.isUnchanged(with: list) else {
                kept += 1
                continue
            }
            do {
                try trashOriginal(url)
                moved.append(url.pathComponents)
            } catch { kept += 1 }
        }
        for original in originals where !original.isInFolder && !isMoved(original.url) {
            guard original.isUnchanged else {
                kept += 1
                continue
            }
            do { try trashOriginal(original.url) } catch { kept += 1 }
        }
        return kept
    }
}
