import Foundation
import SealedSealCore

extension VaultBrowser {
    /// Creates a folder in the open one and selects it, unless the user is just selecting, perhaps to move items there.
    public func createFolder(named name: String) async {
        guard case .folder(let parent) = location else { return }
        var created: FileID?
        await change { created = try await service.createFolder(named: name, in: parent).id }
        if let created, !isSelecting { select(created) }
    }

    public func rename(_ id: FileID, to name: String) async {
        guard let entry = entry(id), entry.name != name else { return }
        await change { _ = try await service.rename(id, to: name) }
    }

    /// Items that already are in the folder stay untouched.
    public func move(_ ids: [FileID], into parent: FileID?) async {
        let known = Dictionary((folders.map(\.entry) + items).map { ($0.id, $0.parentID) }) { _, last in last }
        let moved = ids.filter { known[$0].map { $0 != parent } ?? true }
        guard !moved.isEmpty else { return }
        await changeEach(moved) { _ = try await service.move($0, into: parent) }
    }

    /// The folders the items can be moved into: all except the items themselves and everything in them.
    public func moveDestinations(for ids: Set<FileID>) -> [FolderNode] {
        var excludedDepth: Int?
        return folders.filter { node in
            if let depth = excludedDepth, node.depth > depth { return false }
            excludedDepth = ids.contains(node.id) ? node.depth : nil
            return excludedDepth == nil
        }
    }

    public func moveToTrash(_ ids: [FileID]) async {
        await changeEach(ids) { try await service.moveToTrash($0) }
    }

    public func restore(_ ids: [FileID]) async {
        await changeEach(ids) { _ = try await service.restore($0) }
    }

    /// Cannot be undone; the interface asks first.
    public func deletePermanently(_ ids: [FileID]) async {
        await changeEach(ids) { try await service.deletePermanently($0) }
    }

    /// Writes a readable copy of one file outside the vault; the interface warns first.
    public func export(_ id: FileID, to target: URL) async {
        guard !isExporting else { return }
        do {
            try await trackExport { [service] in try await service.export(id, to: target, progress: $0) }
        } catch { report(error) }
    }

    func change(_ body: () async throws -> Void) async {
        do { try await body() } catch { report(error) }
        await reload()
    }

    /// One failure does not stop the rest; the first one is reported.
    func changeEach(_ ids: [FileID], _ body: (FileID) async throws -> Void) async {
        await change {
            var failure: (any Error)?
            for id in ids {
                do { try await body(id) } catch VaultError.locked { throw VaultError.locked } catch {
                    failure = failure ?? error
                }
            }
            if let failure { throw failure }
        }
    }
}
