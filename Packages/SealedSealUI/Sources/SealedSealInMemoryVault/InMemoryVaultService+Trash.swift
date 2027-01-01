import SealedSealCore
import SealedSealUI

/// Emptying the trash.
extension InMemoryVaultService {
    public func trashContents() throws -> TrashContents {
        let items = try trash()
        return TrashContents(items: items, inside: items.flatMap { content(of: $0.id) }.compactMap { entries[$0] })
    }

    public func deletePermanently(_ ids: [FileID], of contents: TrashContents) throws {
        try failIfAsked(.trash)
        try checkUnlocked()
        for id in ids {
            guard let entry = entries[id], entry.trashedAt != nil, contents.contains(entry) else { continue }
            let later = Set(content(of: id).filter { key in entries[key].map { !contents.contains($0) } ?? false })
            for key in later where !ancestors(of: key).contains(where: { later.contains($0.id) }) {
                _ = try update(key) { $0.parentID = nil }
            }
            try deletePermanently(id)
        }
    }

    /// Everything inside a folder.
    func content(of id: FileID) -> [FileID] {
        guard entries[id]?.kind == .folder else { return [] }
        return entries.keys.filter { key in ancestors(of: key).contains { $0.id == id } }
    }
}
