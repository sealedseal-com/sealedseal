import Foundation
import SealedSealCore
import Synchronization
import Testing

@testable import SealedSealStorage

/// A container as the one shared with the extension, and made-up sources.
struct TestHandoff {
    let vaultID: UUID
    let vaultKey: VaultKey
    let container: URL
    private let directory: TemporaryDirectory

    init(vaultID: UUID = UUID(), vaultKey: VaultKey = VaultKey()) throws {
        (self.vaultID, self.vaultKey) = (vaultID, vaultKey)
        directory = try TemporaryDirectory()
        container = directory.url.appending(path: "Group/Library/Handoff")
    }

    var folder: HandoffFolder { HandoffFolder(container: container, vaultID: vaultID) }

    func writer(
        fileSystem: any FileSystem = PosixFileSystem(), thumbnails: any ThumbnailRendering = SystemThumbnailRenderer(),
        availableMemory: Int? = nil
    ) -> HandoffWriter {
        HandoffWriter(
            container: container, vaultID: vaultID, vaultKey: vaultKey,
            environment: StorageEnvironment(
                fileSystem: fileSystem, chunkSize: TestVault.chunkSize, thumbnails: thumbnails),
            availableMemory: { availableMemory })
    }

    func makeSource(_ name: String, _ content: Data) throws -> URL {
        let url = directory.url.appending(path: name)
        try content.write(to: url)
        return url
    }

    func names(in path: String) -> [String] {
        (try? PosixFileSystem().names(in: folder.url.appending(path: path)).sorted()) ?? []
    }

    /// Opened only with the core, as any program that knows the format v1 would do it.
    func open(_ recordName: String) throws -> Opened {
        let item = folder.ready.appending(path: recordName)
        let entry = try CatalogCipher(vaultKey: vaultKey).open(
            Data(contentsOf: item.appending(path: "entry")), recordName: recordName)
        let layout = try #require(entry.layout)
        let opener = FileOpener(
            cipher: ChunkCipher(key: vaultKey.fileKey(for: entry.id), fileID: entry.id), layout: layout)
        #expect(names(in: "ready/\(recordName)/chunks") == (0..<layout.chunkCount).map(String.init).sorted())
        let content = try (0..<layout.chunkCount).map {
            try opener.open(chunk: Data(contentsOf: item.appending(path: "chunks/\($0)")), index: $0)
        }
        let thumbnail = try? Data(contentsOf: item.appending(path: "thumbnail"))
        return Opened(
            entry: entry, content: content.reduce(Data(), +),
            thumbnail: try thumbnail.map { try ThumbnailCipher(vaultKey: vaultKey).open($0, for: entry.id) })
    }

    struct Opened {
        let entry: CatalogEntry
        let content: Data
        let thumbnail: Data?
    }
}

@Suite(.timeLimit(.minutes(5))) struct HandoffWriterTests {
    private let handoff: TestHandoff
    private let content = Data((0..<2500).map { UInt8($0 % 251) })

    init() throws { handoff = try TestHandoff() }

    private func expectNothingLeft() {
        #expect(handoff.names(in: "ready").isEmpty)
        #expect(handoff.names(in: "staging").isEmpty)
    }

    // MARK: Whole files

    @Test(arguments: [0, 1024, 2500]) func handoffOpensWithFormatV1(length: Int) async throws {
        let source = try handoff.makeSource("Poznámky.txt", content.prefix(length))
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        try await handoff.writer().write(source)

        let recordName = try #require(handoff.names(in: "ready").first)
        #expect(handoff.names(in: "ready").count == 1 && handoff.names(in: "staging").isEmpty)
        #expect(UUID(uuidString: recordName)?.uuidString.lowercased() == recordName)
        let opened = try handoff.open(recordName)
        #expect(opened.content == content.prefix(length) && opened.thumbnail == nil)
        #expect(opened.entry.name == "Poznámky.txt" && opened.entry.kind == .text && opened.entry.parentID == nil)
        #expect(opened.entry.originalDate == date)
        #expect(try Data(contentsOf: source) == content.prefix(length))
    }

    @Test func thumbnailIsSealedForFile() async throws {
        let source = try handoff.makeSource("a.jpg", TestMedia.photo(width: 600, height: 300))
        try await handoff.writer().write(source, named: "Dovolená.jpg")
        let opened = try handoff.open(try #require(handoff.names(in: "ready").first))
        #expect(opened.entry.name == "Dovolená.jpg" && opened.entry.kind == .photo)
        #expect(try #require(opened.thumbnail).starts(with: [0xff, 0xd8]))
    }

    @Test func containerIsExcludedFromBackup() async throws {
        try await handoff.writer().write(try handoff.makeSource("a.txt", content))
        let values = try handoff.container.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(values.isExcludedFromBackup == true)
    }

    @Test func noReadableBytesInContainer() async throws {
        let photo = try TestMedia.photo(width: 600, height: 300)
        let image = Data("made-up thumbnail that must not be readable".utf8)
        let writer = handoff.writer(thumbnails: FakeRenderer { image })
        try await writer.write(try handoff.makeSource("Tajná smlouva.txt", content))
        try await writer.write(try handoff.makeSource("Tajná fotka.jpg", photo))

        let secrets = [
            Data("Tajn".utf8), Data("smlouva".utf8), Data("fotka".utf8), content.prefix(24), photo.suffix(24),
            image.prefix(24), handoff.vaultKey.rawBytes,
        ]
        let files = FileManager.default.enumerator(at: handoff.container, includingPropertiesForKeys: nil)
        var fileCount = 0
        for url in try #require(files).allObjects.compactMap({ $0 as? URL }) {
            #expect(!secrets.contains { Data(url.path.utf8).range(of: $0) != nil })
            guard let data = try? Data(contentsOf: url) else { continue }
            fileCount += 1
            #expect(!secrets.contains { data.range(of: $0) != nil })
        }
        #expect(fileCount > 6)
    }

    // MARK: Interruptions

    @Test func interruptedWriteIsNeverReady() async throws {
        let photo = try TestMedia.photo(width: 60, height: 30)
        for operation in 1...100 {
            let handoff = try TestHandoff()
            let source = try handoff.makeSource("a.jpg", photo)
            let fileSystem = FaultyFileSystem(.crash(atOperation: operation))
            do {
                try await handoff.writer(fileSystem: fileSystem).write(source)
                #expect(handoff.names(in: "ready").count == 1)
                // The loop has really covered the writing.
                #expect(operation > 12)
                return
            } catch {
                #expect(error is SimulatedCrash)
                // After the move the file is whole, although nobody was told.
                for name in handoff.names(in: "ready") {
                    let opened = try handoff.open(name)
                    #expect(opened.content == photo && opened.thumbnail != nil)
                }
            }
        }
        Issue.record("The write never succeeded")
    }

    @Test func fullDiskLeavesNothing() async throws {
        let source = try handoff.makeSource("a.txt", content)
        // Three chunks and the entry.
        for write in 1...4 {
            let writer = handoff.writer(fileSystem: FaultyFileSystem(.diskFull(atWrite: write)))
            await #expect(throws: StorageError.diskFull) { try await writer.write(source) }
            expectNothingLeft()
        }
        let fileSystem = FaultyFileSystem(availableCapacity: Int64(content.count + 3 * ChunkCipher.overhead - 1))
        await #expect(throws: StorageError.diskFull) { try await handoff.writer(fileSystem: fileSystem).write(source) }
        #expect(fileSystem.writeCount == 0)
        expectNothingLeft()
    }

    /// After the third chunk only the entry is missing.
    @Test(arguments: [1, 3], [true, false])
    func cancelLeavesNothing(afterChunk chunk: Int, isClosed: Bool) async throws {
        let source = try handoff.makeSource("a.txt", content)
        let writer = handoff.writer()
        let count = Mutex(0)
        await #expect {
            try await writer.write(source) { _ in
                let current = count.withLock {
                    $0 += 1
                    return $0
                }
                // The file is not visible while it is being written.
                #expect(handoff.names(in: "ready").isEmpty && handoff.names(in: "staging").count == 1)
                guard current == chunk else { return }
                if isClosed { writer.close() } else { withUnsafeCurrentTask { $0?.cancel() } }
            }
        } throws: { error in
            isClosed ? error as? StorageError == .closed : error is CancellationError
        }
        expectNothingLeft()
    }

    /// `close` may come after the last check of the writer. It must not return before a file that will still be shown.
    @Test func closeWaitsForFileBeingFinished() async throws {
        let source = try handoff.makeSource("a.txt", content)
        let fileSystem = FaultyFileSystem()
        let writer = handoff.writer(fileSystem: fileSystem)
        let closed = DispatchSemaphore(value: 0)
        let returnedEarly = Mutex(false)
        fileSystem.beforeMove.withLock {
            $0 = {
                Thread.detachNewThread {
                    writer.close()
                    closed.signal()
                }
                // Long enough for a `close` that does not wait; one that does can never return here.
                let isEarly = closed.wait(timeout: .now() + 0.2) == .success
                returnedEarly.withLock { $0 = isEarly }
            }
        }
        try await writer.write(source)
        #expect(!returnedEarly.withLock { $0 })
        #expect(try handoff.open(try #require(handoff.names(in: "ready").first)).content == content)
        await #expect(throws: StorageError.closed) { try await writer.write(source) }
    }

    @Test func closedWriterHasNoKey() async throws {
        let writer = handoff.writer()
        writer.close()
        let source = try handoff.makeSource("a.txt", content)
        await #expect(throws: StorageError.closed) { try await writer.write(source) }
        expectNothingLeft()
    }

    @Test(arguments: [0, 1, 5000]) func changedSourceIsRefused(appendedBytes: Int) async throws {
        let source = try handoff.makeSource("a.txt", content)
        await #expect(throws: StorageError.sourceChanged) {
            try await handoff.writer().write(source) { _ in
                do {
                    let file = try FileHandle(forWritingTo: source)
                    if appendedBytes == 0 { try file.write(contentsOf: Data(count: 10)) }
                    try file.seekToEnd()
                    try file.write(contentsOf: Data(count: appendedBytes))
                    try file.close()
                } catch {
                    Issue.record(error)
                }
            }
        }
        expectNothingLeft()
    }

    @Test func oneBadFileDoesNotStopOthers() async throws {
        let writer = handoff.writer()
        try await writer.write(try handoff.makeSource("a.txt", content))
        await #expect(throws: StorageError.notARegularFile) {
            try await writer.write(handoff.container.deletingLastPathComponent())
        }
        await #expect(throws: StorageError.sourceUnreadable) {
            try await writer.write(handoff.container.appending(path: "missing.txt"))
        }
        try await writer.write(try handoff.makeSource("c.txt", content))
        #expect(handoff.names(in: "ready").count == 2 && handoff.names(in: "staging").isEmpty)
    }

    // MARK: Memory

    @Test func lowMemorySkipsThumbnail() async throws {
        let source = try handoff.makeSource("a.jpg", TestMedia.photo(width: 600, height: 300))
        let needed = ThumbnailMemory.reserve + 4 * 600 * 300
        for (memory, hasThumbnail) in [(needed - 1, false), (needed, true)] {
            let before = Set(handoff.names(in: "ready"))
            try await handoff.writer(availableMemory: memory).write(source)
            let name = try #require(Set(handoff.names(in: "ready")).subtracting(before).first)
            let opened = try handoff.open(name)
            #expect((opened.thumbnail != nil) == hasThumbnail)
            #expect(try opened.content == Data(contentsOf: source))
        }
    }
}
