import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

@Suite struct StatusTests {
    @Test func countsChunksAndBytes() async throws {
        let vault = try TestVault()
        let store = try vault.create()
        #expect(try await store.usage() == (0, 0))
        let folder = try await store.createFolder(named: "Folder", in: nil)
        let file = try await store.importFile(at: vault.makeSource("a.txt", length: 2500), into: folder.id)
        let empty = try await store.importFile(at: vault.makeSource("empty.txt", length: 0))
        #expect(try await store.chunkCounts(of: file.id) == (3, 3))
        #expect(try await store.chunkCounts(of: empty.id) == (1, 1))
        #expect(try await store.usage() == (2500, 2500))
        await #expect(throws: StorageError.itemNotFound) { _ = try await store.chunkCounts(of: folder.id) }

        try FileManager.default.removeItem(at: vault.root.appending(path: "chunks/\(file.id.hex)/1"))
        #expect(try await store.chunkCounts(of: file.id) == (2, 3))
        try await store.moveToTrash(folder.id)
        #expect(try await store.usage() == (2500, 2500))
        try await store.deletePermanently(folder.id)
        #expect(try await store.usage() == (0, 0))
        await store.close()
        await #expect(throws: StorageError.closed) { _ = try await store.usage() }
        await #expect(throws: StorageError.closed) { _ = try await store.chunkCounts(of: empty.id) }
    }
}
