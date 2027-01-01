import SealedSealCore
import SealedSealStorage
import SealedSealUI

extension StoredVaultService {
    public func moveToTrash(_ id: FileID) async throws {
        try await change { try await $0.moveToTrash(id) }
    }

    public func trash() async throws -> [CatalogEntry] {
        let store = try openStore()
        return try await mappingErrors { try await store.trash() }
    }

    public func restore(_ id: FileID) async throws -> CatalogEntry {
        try await change { store in
            try await Self.checkIsListedInTrash(id, of: store)
            return try await store.restore(id)
        }
    }

    public func deletePermanently(_ id: FileID) async throws {
        try await change { store in
            try await Self.checkIsListedInTrash(id, of: store)
            try await store.deletePermanently(id)
        }
    }

    public func trashContents() async throws -> TrashContents {
        let store = try openStore()
        return try await mappingErrors { try await store.trashContents() }
    }

    public func deletePermanently(_ ids: [FileID], of contents: TrashContents) async throws {
        try await change { try await $0.deletePermanently(ids, of: contents) }
    }

    /// The storage also accepts an item inside a folder in the trash, which `VaultService` does not allow.
    private static func checkIsListedInTrash(_ id: FileID, of store: VaultStore) async throws {
        guard try await store.item(id).trashedAt != nil else { throw VaultError.itemNotFound }
    }
}
