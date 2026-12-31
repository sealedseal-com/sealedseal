import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

@Suite(.timeLimit(.minutes(5))) struct HandoffTakeOverTests {
    private let state: State

    /// An empty vault and a container for it.
    private struct State {
        let vault: TestVault
        let handoff: TestHandoff

        init() async throws {
            vault = try TestVault()
            await (try vault.create()).close()
            let header = try #require(try VaultStore.storedHeader(at: vault.root))
            handoff = try TestHandoff(vaultID: header.vaultID, vaultKey: vault.vaultKey)
        }

        /// Hands over a file and returns the name of its directory.
        @discardableResult func handOver(_ name: String, _ content: Data) async throws -> String {
            let before = Set(handoff.names(in: "ready"))
            try await handoff.writer().write(try handoff.makeSource("source", content), named: name)
            return try #require(Set(handoff.names(in: "ready")).subtracting(before).first)
        }

        func item(_ recordName: String) -> URL { handoff.folder.ready.appending(path: recordName) }
    }

    private let content = Data((0..<2500).map { UInt8($0 % 251) })

    init() async throws { state = try await State() }

    private func takeOver(_ store: VaultStore) async throws -> HandoffReport {
        try await store.takeOverHandoff(from: state.handoff.container)
    }

    // MARK: Whole files

    @Test(arguments: [0, 1024, 2500], [true, false])
    func contentIsTakenOver(length: Int, canClone: Bool) async throws {
        try await state.handOver("Poznámky.txt", content.prefix(length))
        let store = try state.vault.open(fileSystem: FaultyFileSystem(canClone: canClone))
        let report = try await takeOver(store)
        await store.close()
        let entry = try #require(report.added.first)
        #expect(report.added.count == 1 && report.problems.isEmpty)
        #expect(entry.name == "Poznámky.txt" && entry.kind == .text && entry.parentID == nil)
        #expect(try await state.vault.storedPlaintext(entry) == content.prefix(length))
        #expect(state.handoff.names(in: "ready").isEmpty)
        #expect(try state.vault.names(in: "staging").isEmpty)
    }

    @Test(arguments: ["a.docx", "b.qqq", "Makefile"], [0, 2500])
    func otherFileIsTakenOver(name: String, length: Int) async throws {
        try await state.handOver(name, content.prefix(length))
        let report = try await takeOver(try state.vault.open())
        let entry = try #require(report.added.first)
        #expect(entry.name == name && entry.kind == .other && report.problems.isEmpty)
        #expect(try await state.vault.storedPlaintext(entry) == content.prefix(length))
    }

    @Test func takenOverFileIsQueuedForUpload() async throws {
        let recordName = try await state.handOver("a.jpg", TestMedia.photo(width: 600, height: 300))
        let handedOver = try state.handoff.open(recordName)
        let store = try state.vault.open()
        let entry = try #require(try await takeOver(store).added.first)
        #expect(entry.id == handedOver.entry.id && entry.originalDate == handedOver.entry.originalDate)
        #expect(try await store.thumbnail(of: entry.id) == handedOver.thumbnail)

        let newName = try await store.recordName(of: entry.id)
        #expect(newName != recordName)
        let vault = state.vault
        #expect(
            try vault.query("SELECT kind, key, operation FROM outbox WHERE kind <> 'header' ORDER BY kind") == [
                [.text("entry"), .text(newName), .text("save")],
                [.text("thumbnail"), .text(entry.id.hex), .text("save")],
            ])
        // Exactly the rows of an import.
        let chunkCount = Int64(try #require(entry.layout).chunkCount)
        #expect(
            try vault.query("SELECT file_id, chunk_count, uploaded FROM contents")
                == [[.text(entry.id.hex), .int(chunkCount), .int(0)]])
        #expect(try vault.query("SELECT count(*) FROM chunks WHERE uploaded = 0") == [[.int(chunkCount)]])
    }

    @Test func takenNameGetsNumber() async throws {
        let store = try state.vault.open()
        let imported = try await store.importFile(at: state.vault.makeSource("a.txt", length: 10))
        for _ in 0..<2 { try await state.handOver("a.txt", content) }
        let names = try await takeOver(store).added.map(\.name)
        #expect(Set(names + [imported.name]).count == 3)
        #expect(try await store.children(of: nil).count == 3)
    }

    @Test func missingContainerIsEmpty() async throws {
        let store = try state.vault.open()
        #expect(try await takeOver(store) == HandoffReport())
        #expect(!FileManager.default.fileExists(atPath: state.handoff.container.path))
    }

    @Test func otherVaultIsUntouched() async throws {
        let other = try TestHandoff()
        let writer = HandoffWriter(
            container: state.handoff.container, vaultID: other.vaultID, vaultKey: other.vaultKey)
        try await writer.write(try other.makeSource("a.txt", content))
        let folder = HandoffFolder(container: state.handoff.container, vaultID: other.vaultID)
        let before = try PosixFileSystem().names(in: folder.ready)
        #expect(before.count == 1)
        #expect(try await takeOver(state.vault.open()) == HandoffReport())
        #expect(try PosixFileSystem().names(in: folder.ready) == before)
    }

    // MARK: Interruptions

    /// The process dies at each operation; the next start must end with the file in the vault exactly once.
    @Test func crashKeepsFileAndNeverDuplicatesIt() async throws {
        let photo = try TestMedia.photo(width: 60, height: 30)
        var (lostNothing, leftovers) = (0, 0)
        for operation in 1...100 {
            let state = try await State()
            let recordName = try await state.handOver("a.jpg", photo)
            let counter = FaultyFileSystem()
            await (try state.vault.open(fileSystem: counter)).close()
            let fault = FaultyFileSystem.Fault.crash(atOperation: counter.operationCount + operation)
            // Not closed, exactly as after a kill.
            let result: Result<HandoffReport, any Error>
            do {
                let store = try state.vault.open(fileSystem: FaultyFileSystem(fault))
                result = .success(try await store.takeOverHandoff(from: state.handoff.container))
            } catch {
                result = .failure(error)
            }
            let isLeft = !state.handoff.names(in: "ready").isEmpty

            let reopened = try state.vault.open()
            let second = try await reopened.takeOverHandoff(from: state.handoff.container)
            #expect(second.problems.isEmpty && state.handoff.names(in: "ready").isEmpty)
            switch result {
            case .success(let first):
                #expect(first.added.count == 1 && second.added.isEmpty)
                if isLeft { leftovers += 1 }
            case .failure(let error):
                #expect(error is SimulatedCrash)
                #expect(isLeft && second.added.count == 1, "\(recordName) at \(operation)")
                lostNothing += 1
            }
            let files = try await reopened.children(of: nil)
            await reopened.close()
            #expect(files.count == 1)
            #expect(try await state.vault.storedPlaintext(try #require(files.first)) == photo)
            if case .success = result, !isLeft {
                // The loop has really covered both sides of the commit.
                #expect(lostNothing > 8 && leftovers > 0)
                return
            }
        }
        Issue.record("The handoff was never taken over")
    }

    /// Only the removal of the handoff failed, and the file was deleted before the next attempt.
    @Test func deletedFileDoesNotComeBack() async throws {
        let recordName = try await state.handOver("a.txt", content)
        let copy = state.handoff.container.appending(path: "copy")
        try FileManager.default.copyItem(at: state.item(recordName), to: copy)
        let store = try state.vault.open()
        let entry = try #require(try await takeOver(store).added.first)
        try await store.moveToTrash(entry.id)
        try await store.deletePermanently(entry.id)
        try FileManager.default.moveItem(at: copy, to: state.item(recordName))

        #expect(try await takeOver(store) == HandoffReport())
        #expect(try await store.children(of: nil).isEmpty)
        #expect(state.handoff.names(in: "ready").isEmpty)
    }

    /// While one call copies the chunk, another one takes the file over, and the user deletes it.
    @Test(arguments: [true, false]) func overlappingCallsAddFileOnce(isDeleted: Bool) async throws {
        try await state.handOver("a.txt", content.prefix(100))
        let fileSystem = FaultyFileSystem()
        let store = try state.vault.open(fileSystem: fileSystem)
        let container = state.handoff.container
        let done = DispatchSemaphore(value: 0)
        fileSystem.afterClone.withLock {
            $0 = {
                Task.detached {
                    await Self.takeOverFirst(store, from: container, isDeleted: isDeleted)
                    done.signal()
                }
                _ = done.wait(timeout: .now() + 60)
            }
        }
        #expect(try await takeOver(store) == HandoffReport())
        #expect(try await store.children(of: nil).count == (isDeleted ? 0 : 1))
        #expect(try state.vault.names(in: "staging").isEmpty)
    }

    private static func takeOverFirst(_ store: VaultStore, from container: URL, isDeleted: Bool) async {
        do {
            let entry = try #require(try await store.takeOverHandoff(from: container).added.first)
            guard isDeleted else { return }
            try await store.moveToTrash(entry.id)
            try await store.deletePermanently(entry.id)
        } catch {
            Issue.record(error)
        }
    }

    @Test func fullDiskKeepsHandoff() async throws {
        let recordName = try await state.handOver("a.txt", content)
        let sealedSize = Int64(content.count + 3 * ChunkCipher.overhead)
        let full = FaultyFileSystem(availableCapacity: sealedSize - 1, canClone: false)
        let store = try state.vault.open(fileSystem: full)
        #expect(try await takeOver(store).problems == [.failed(.diskFull)])
        #expect(try state.handoff.open(recordName).content == content)
        #expect(try state.vault.names(in: "staging").isEmpty)
        await store.close()

        let enough = FaultyFileSystem(availableCapacity: sealedSize, canClone: false)
        #expect(try await takeOver(state.vault.open(fileSystem: enough)).added.count == 1)
    }

    @Test func closedVaultStops() async throws {
        let recordName = try await state.handOver("a.txt", content)
        let store = try state.vault.open()
        await store.close()
        await #expect(throws: StorageError.closed) { try await takeOver(store) }
        #expect(try state.handoff.open(recordName).content == content)
    }

    // MARK: Files that cannot be taken over

    enum Damage: CaseIterable {
        case missingChunk, extraChunk, shortChunk, linkedChunk, entry, foreignEntry, newerEntry
    }

    @Test(arguments: Damage.allCases) func damagedFileIsKeptAndReported(damage: Damage) async throws {
        let bad = try await state.handOver("bad.txt", content)
        let good = try await state.handOver("good.txt", content)
        let (item, manager) = (state.item(bad), FileManager.default)
        let (chunk, entry) = (item.appending(path: "chunks/1"), item.appending(path: "entry"))
        switch damage {
        case .missingChunk: try manager.removeItem(at: chunk)
        case .extraChunk: try Data([1]).write(to: item.appending(path: "chunks/3"))
        case .shortChunk: try Data(contentsOf: chunk).dropLast().write(to: chunk)
        case .linkedChunk:
            try manager.removeItem(at: chunk)
            try manager.createSymbolicLink(at: chunk, withDestinationURL: state.item(good).appending(path: "chunks/1"))
        case .entry:
            var data = try Data(contentsOf: entry)
            data[data.count - 1] ^= 1
            try data.write(to: entry)
        case .foreignEntry: try Data(contentsOf: state.item(good).appending(path: "entry")).write(to: entry)
        case .newerEntry:
            var data = try Data(contentsOf: entry)
            data[0] = 99
            try data.write(to: entry)
        }
        let before = try manager.subpathsOfDirectory(atPath: item.path).sorted()

        let store = try state.vault.open()
        let report = try await takeOver(store)
        #expect(report.added.map(\.name) == ["good.txt"])
        #expect(report.problems == [damage == .newerEntry ? .newerVersion : .damaged])
        #expect(state.handoff.names(in: "ready") == [bad])
        #expect(try manager.subpathsOfDirectory(atPath: item.path).sorted() == before)
        #expect(try state.vault.names(in: "chunks").count == 1 && state.vault.names(in: "staging").isEmpty)
    }

    @Test func damagedThumbnailIsLeftOut() async throws {
        let recordName = try await state.handOver("a.jpg", TestMedia.photo(width: 60, height: 30))
        try Data(count: 100).write(to: state.item(recordName).appending(path: "thumbnail"))
        let store = try state.vault.open()
        let entry = try #require(try await takeOver(store).added.first)
        #expect(try await store.thumbnail(of: entry.id) == nil)
    }

    // MARK: Cleanup

    @Test func onlyOldUnlockedStagingIsRemoved() async throws {
        let handoff = state.handoff
        try await state.handOver("a.txt", content)
        let store = handoff.folder.store(PosixFileSystem())
        let (running, new, old) = (try store.makeStaging(), try store.makeStaging(), try store.makeStaging())
        new.unlock()
        old.unlock()
        for area in [running, old] {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSinceNow: -3700)], ofItemAtPath: area.directory.path)
        }
        _ = try await takeOver(state.vault.open())
        #expect(
            handoff.names(in: "staging") == [running, new].map(\.directory.lastPathComponent).sorted())
        running.unlock()
    }
}
