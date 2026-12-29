import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

@Suite struct ChunkStoreTests {
    private let directory: TemporaryDirectory
    private let store: ChunkStore
    private let id = FileID()

    init() throws {
        directory = try TemporaryDirectory()
        store = ChunkStore(root: directory.url, fileSystem: PosixFileSystem())
    }

    @Test func fileIDHexRoundTrips() throws {
        let id = try FileID(bytes: Data(repeating: 0xAB, count: 16))
        #expect(id.hex == String(repeating: "ab", count: 16))
        #expect(FileID(hex: id.hex) == id)
        let small = try FileID(bytes: Data(0..<16))
        #expect(small.hex == "000102030405060708090a0b0c0d0e0f")
        #expect(FileID(hex: small.hex) == small)

        #expect(FileID(hex: String(repeating: "a", count: 31)) == nil)
        #expect(FileID(hex: String(repeating: "z", count: 32)) == nil)
        // Only the canonical form is accepted, so one file cannot have two names.
        #expect(FileID(hex: String(repeating: "AB", count: 16)) == nil)
        #expect(FileID(hex: String(repeating: "+a", count: 16)) == nil)
    }

    @Test func adoptedChunksAreReadable() throws {
        // The first one has the size of a real sealed chunk.
        let chunks = [randomData(ChunkLayout.defaultChunkSize + ChunkCipher.overhead), randomData(1000), Data()]
        try adopt(chunks, as: id)

        #expect(try chunks.indices.map { try store.read(id, index: $0) } == chunks)
        #expect(try store.localIndexes(of: id) == [0, 1, 2])
        #expect(try names("staging").isEmpty)
        let attributes = try FileManager.default.attributesOfItem(atPath: url("chunks/\(id.hex)/0").path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
    }

    @Test func adoptRefusesExistingContent() throws {
        let first = randomData(100)
        try adopt([first], as: id)
        #expect(throws: StorageError.io(errno: EEXIST)) { try adopt([randomData(100), randomData(100)], as: id) }
        #expect(try store.read(id, index: 0) == first)
        #expect(try store.localIndexes(of: id) == [0])
    }

    @Test func adoptRefusesExistingEmptyDirectory() throws {
        try adopt([], as: id)
        #expect(throws: StorageError.io(errno: EEXIST)) { try adopt([randomData(100)], as: id) }
        #expect(try store.localIndexes(of: id).isEmpty)
    }

    @Test func singleChunkIsAdded() throws {
        let chunks = [randomData(100), randomData(200)]
        let other = FileID()
        try adopt([chunks[0]], as: id)

        let staging = try store.makeStaging()
        try store.write(chunks[1], index: 1, to: staging)
        try store.adoptChunk(1, from: staging, into: id)
        try store.write(chunks[0], index: 0, to: staging)
        #expect(throws: StorageError.io(errno: EEXIST)) { try store.adoptChunk(0, from: staging, into: id) }
        // A file with no chunk on this device yet.
        try store.adoptChunk(0, from: staging, into: other)
        store.discard(staging)

        #expect(try [0, 1].map { try store.read(id, index: $0) } == chunks)
        #expect(try store.localIndexes(of: other) == [0])
        #expect(try names("staging").isEmpty)
    }

    @Test func missingChunkIsNotLocal() throws {
        #expect(throws: StorageError.contentNotLocal(chunks: [5])) { try store.read(id, index: 5) }
        try adopt([randomData(100)], as: id)
        #expect(throws: StorageError.contentNotLocal(chunks: [5])) { try store.read(id, index: 5) }
    }

    @Test func fullDiskIsReported() throws {
        let store = ChunkStore(root: directory.url, fileSystem: FaultyFileSystem(.diskFull(atWrite: 2)))
        let staging = try store.makeStaging()
        try store.write(randomData(100), index: 0, to: staging)
        #expect(throws: StorageError.diskFull) { try store.write(randomData(100), index: 1, to: staging) }
        store.discard(staging)
        #expect(try names("staging").isEmpty)
    }

    @Test(arguments: [ENOSPC, EDQUOT])
    func systemErrorOfFullDiskIsMapped(code: Int32) {
        #expect(StorageError(errno: code) == .diskFull)
        #expect(StorageError(errno: EIO) == .io(errno: EIO))
    }

    @Test func leftoversAreRemoved() throws {
        let chunks = [randomData(100), randomData(200)]
        let unknown = FileID()
        let released = FileID()
        try adopt(chunks, as: id)
        try adopt([randomData(100)], as: unknown)
        try adopt([randomData(100)], as: released)
        try PosixFileSystem().write(randomData(100), to: url("chunks/\(id.hex)/9"))
        let staging = try store.makeStaging()
        try store.write(randomData(100), index: 0, to: staging)
        staging.unlock()

        try store.removeLeftovers(known: [id: [0, 1], released: []])

        #expect(try names("chunks") == [id.hex])
        #expect(try store.localIndexes(of: id) == [0, 1])
        #expect(try [0, 1].map { try store.read(id, index: $0) } == chunks)
        #expect(try names("staging").isEmpty)
    }

    @Test func cleanupOfNewVaultIsHarmless() throws {
        try store.removeLeftovers(known: [:])
        #expect(try PosixFileSystem().names(in: directory.url).isEmpty)
    }

    @Test func runningImportSurvivesCleanup() throws {
        let chunk = randomData(100)
        let staging = try store.makeStaging()
        try store.write(chunk, index: 0, to: staging)
        try store.removeLeftovers(known: [:])

        #expect(try names("staging") == [staging.directory.lastPathComponent])
        try store.adopt(staging, as: id)
        #expect(try store.read(id, index: 0) == chunk)
    }

    @Test func removingTwiceIsHarmless() throws {
        try adopt([randomData(100)], as: id)
        try store.remove(id)
        try store.remove(id)
        #expect(try store.localIndexes(of: id).isEmpty)
    }

    /// Whatever operation the process dies at, the file is either complete or removed by the next cleanup.
    @Test func crashLeavesAllOrNothing() throws {
        let chunks = [randomData(100), randomData(200)]
        var crashes = 0
        while true {
            let id = FileID()
            let fileSystem = FaultyFileSystem(.crash(atOperation: crashes + 1))
            do {
                try adopt(chunks, as: id, in: ChunkStore(root: directory.url, fileSystem: fileSystem))
                break
            } catch is SimulatedCrash {
                crashes += 1
            }
            let left = try store.localIndexes(of: id)
            #expect(left.isEmpty || left == [0, 1])
            for index in left {
                #expect(try store.read(id, index: index) == chunks[index])
            }
            try store.removeLeftovers(known: [:])
            #expect(try names("chunks").isEmpty)
            #expect(try names("staging").isEmpty)
        }
        #expect(crashes >= 7)
    }

    private func adopt(_ chunks: [Data], as id: FileID, in other: ChunkStore? = nil) throws {
        let store = other ?? store
        let staging = try store.makeStaging()
        defer { store.discard(staging) }
        for (index, chunk) in chunks.enumerated() {
            try store.write(chunk, index: index, to: staging)
        }
        try store.adopt(staging, as: id)
    }

    private func url(_ path: String) -> URL { directory.url.appending(path: path) }

    /// The names in a directory of the vault; a directory that does not exist yet is empty.
    private func names(_ path: String) throws -> [String] {
        guard FileManager.default.fileExists(atPath: url(path).path) else { return [] }
        return try PosixFileSystem().names(in: url(path))
    }

    private func randomData(_ count: Int) -> Data {
        var data = Data(count: count)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        return data
    }
}
