import Foundation
import SealedSealCore
import Synchronization
import Testing

@testable import SealedSealStorage

@Suite struct ImportTests {
    private let vault: TestVault

    init() throws {
        vault = try TestVault()
    }

    @Test(arguments: [0, 1, 1024, 1025, 5000])
    func importedFileIsStored(length: Int) async throws {
        let source = try vault.makeSource("Smlouva.PDF", length: length)
        let store = try vault.create()
        let folder = try await store.createFolder(named: "Smlouvy", in: nil)
        let imported = try await store.importFile(at: source, into: folder.id)
        await store.close()

        let reopened = try vault.open()
        let entry = try await reopened.item(imported.id)
        #expect(try await reopened.children(of: folder.id) == [entry])
        #expect(entry.name == "Smlouva.PDF")
        #expect(entry.kind == .pdf)
        #expect(entry.layout == ChunkLayout(chunkSize: 1024, plaintextLength: Int64(length)))

        let hex = SQLValue.text(entry.id.hex)
        let chunkCount = try #require(entry.layout).chunkCount
        #expect(
            try vault.query("SELECT file_id, chunk_count, uploaded, last_use FROM contents") == [
                [hex, .int(Int64(chunkCount)), .int(0), .int(1)]
            ])
        #expect(try await SyncStore(root: vault.root).nextUpload()?.id == entry.id)
        // The folder and the file.
        #expect(
            try vault.query(
                "SELECT count(*) FROM outbox JOIN entries ON key = record_name WHERE kind = 'entry'") == [[.int(2)]])
        #expect(try vault.names(in: "staging").isEmpty)
        #expect(try await vault.storedPlaintext(entry) == Data(contentsOf: source))
    }

    @Test func largeFileIsStored() async throws {
        let source = try vault.makeSource("a.mov", length: 10_000_000)
        let entry = try await vault.create(chunkSize: ChunkLayout.defaultChunkSize).importFile(at: source)
        #expect(entry.layout?.chunkCount == 3)
        #expect(try await vault.storedPlaintext(entry) == Data(contentsOf: source))
    }

    @Test func storedChunksAreCoreFormat() async throws {
        let source = try vault.makeSource("a.jpg", length: 2500)
        let entry = try await vault.create().importFile(at: source)
        let rows = try vault.query("SELECT idx, size FROM chunks ORDER BY idx")
        #expect(rows == [[.int(0), .int(1053)], [.int(1), .int(1053)], [.int(2), .int(481)]])
        let content = try Data(contentsOf: source)
        for (index, size) in [1053, 1053, 481].enumerated() {
            let chunk = try Data(contentsOf: vault.root.appending(path: "chunks/\(entry.id.hex)/\(index)"))
            #expect(chunk.count == size)
            #expect(chunk.first == 1)
            #expect(chunk.range(of: content[(index * 1024)..<(index * 1024 + 16)]) == nil)
        }
    }

    @Test func givenNameReplacesNameOfSource() async throws {
        let source = try vault.makeSource("export.tmp", length: 10)
        let entry = try await vault.create().importFile(at: source, named: " IMG_1.HEIC ")
        #expect(entry.name == "IMG_1.HEIC")
        #expect(entry.kind == .photo)
    }

    /// A known type, an unknown one, none, only an extension and an empty file.
    @Test(arguments: [("a.docx", 5000), ("b.qqq", 2500), ("Makefile", 10), (".hidden", 10), ("c.zip", 0), ("d", 0)])
    func otherFileIsOnlyStored(name: String, length: Int) async throws {
        let source = try vault.makeSource(name, length: length)
        let modified = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: source.path)
        let store = try vault.create()
        let entry = try await store.importFile(at: source)
        #expect(entry.kind == .other && entry.name == name && entry.originalDate == modified)
        #expect(try await store.thumbnail(of: entry.id) == nil)
        #expect(try await vault.storedPlaintext(entry) == Data(contentsOf: source))
        await store.close()
        let reopened = try await vault.open().item(entry.id)
        #expect(reopened.kind == .other && reopened.name == name && reopened.layout == entry.layout)
    }

    /// Also one that looks like a file to the user.
    @Test(arguments: ["x.pdf", "Tool.app", "folder"]) func directoryIsRefused(name: String) async throws {
        let source = vault.root.deletingLastPathComponent().appending(path: name)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let store = try vault.create()
        await #expect(throws: StorageError.notARegularFile) { try await store.importFile(at: source) }
    }

    @Test func unreadableSourceIsReported() async throws {
        let source = try vault.makeSource("a.txt", length: 10)
        let store = try vault.create()
        let before = try vault.snapshot()
        // Fails only when the file is opened, after staging was created.
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: source.path)
        await #expect(throws: StorageError.sourceUnreadable) { try await store.importFile(at: source) }
        try FileManager.default.removeItem(at: source)
        await #expect(throws: StorageError.sourceUnreadable) { try await store.importFile(at: source) }
        #expect(try vault.snapshot() == before)
    }

    @Test func unusableParentIsRefused() async throws {
        let source = try vault.makeSource("a.txt", length: 10)
        let store = try vault.create()
        let file = try await store.importFile(at: source)
        await #expect(throws: StorageError.notAFolder) { try await store.importFile(at: source, into: file.id) }
        await #expect(throws: StorageError.itemNotFound) { try await store.importFile(at: source, into: FileID()) }
        await store.close()
        await #expect(throws: StorageError.closed) { try await store.importFile(at: source) }
    }

    @Test func sameNameTwiceKeepsBoth() async throws {
        let store = try vault.create()
        let firstSource = try vault.makeSource("a.jpg", length: 3000)
        let firstContent = try Data(contentsOf: firstSource)
        let first = try await store.importFile(at: firstSource)
        let second = try await store.importFile(at: vault.makeSource("a.jpg", length: 2000))
        #expect(first.name == "a.jpg")
        #expect(second.name == "a 2.jpg")
        // The later import counts as used more recently.
        #expect(try vault.query("SELECT file_id FROM contents ORDER BY last_use DESC").first == [.text(second.id.hex)])
        #expect(try await vault.storedPlaintext(first) == firstContent)
        #expect(try await vault.storedPlaintext(second) == Data(contentsOf: firstSource))
    }

    @Test func parallelImportsBothSucceed() async throws {
        let store = try vault.create()
        let folder = try await store.createFolder(named: "Smlouvy", in: nil)
        let sources = try ["a.pdf", "b.pdf"].map { try vault.makeSource($0, length: 200 * 1024) }
        async let first = store.importFile(at: sources[0])
        async let second = store.importFile(at: sources[1])
        #expect(try await store.children(of: nil).contains(folder))
        for (entry, source) in zip(try await [first, second], sources) {
            #expect(try await vault.storedPlaintext(entry) == Data(contentsOf: source))
        }
        #expect(try await store.children(of: nil).count == 3)
    }

    @Test func progressGrowsToFileSize() async throws {
        let values = Mutex<[Int64]>([])
        let source = try vault.makeSource("a.mp4", length: 5000)
        _ = try await vault.create().importFile(at: source) { value in values.withLock { $0.append(value) } }
        #expect(values.withLock { $0 } == [1053, 2106, 3159, 4212, 5000 + 5 * 29])
    }

    @Test func sourceStaysUntouched() async throws {
        let source = try vault.makeSource("a.pdf", length: 3000)
        let content = try Data(contentsOf: source)
        let modified = try modificationDate(of: source)
        await (try vault.create()).close()

        let faulty = try vault.open(fileSystem: FaultyFileSystem(.diskFull(atWrite: 2)))
        await #expect(throws: StorageError.diskFull) { try await faulty.importFile(at: source) }
        #expect(try Data(contentsOf: source) == content)
        #expect(try modificationDate(of: source) == modified)

        _ = try await vault.open().importFile(at: source)
        #expect(try Data(contentsOf: source) == content)
        #expect(try modificationDate(of: source) == modified)
    }

    private func modificationDate(of url: URL) throws -> Date {
        try #require(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)
    }
}
