import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

@Suite(.timeLimit(.minutes(5))) struct ImportInterruptionTests {
    // MARK: Crash and full disk

    @Test func crashAtEveryOperationIsAllOrNothing() async throws {
        for operation in 1...100 {
            let state = try await VaultWithFile()
            // Opening the vault uses the file system too; the crash must come later.
            let counter = FaultyFileSystem()
            await (try state.vault.open(fileSystem: counter)).close()
            let fault = FaultyFileSystem.Fault.crash(atOperation: counter.operationCount + operation)
            // Not closed, exactly as after a kill.
            let result = await Result {
                try await state.vault.open(fileSystem: FaultyFileSystem(fault)).importFile(at: state.newSource)
            }

            let reopened = try state.vault.open()
            switch result {
            case .success(let entry):
                #expect(try await reopened.item(entry.id).name == entry.name)
                #expect(try await state.vault.storedPlaintext(entry) == Data(contentsOf: state.newSource))
                // The loop has really covered the import.
                #expect(operation > 8)
                return
            case .failure(let error):
                #expect(error is SimulatedCrash)
                try await state.expectClean(reopened)
            }
        }
        Issue.record("The import never succeeded")
    }

    @Test func fullDiskAtEveryWriteIsClean() async throws {
        let state = try await VaultWithFile()
        for write in 1...3 {
            let store = try state.vault.open(fileSystem: FaultyFileSystem(.diskFull(atWrite: write)))
            await #expect(throws: StorageError.diskFull) { try await store.importFile(at: state.newSource) }
            try await state.expectClean(store)
            await store.close()
        }
        // The fourth write would be one more than the import needs.
        let store = try state.vault.open(fileSystem: FaultyFileSystem(.diskFull(atWrite: 4)))
        let entry = try await store.importFile(at: state.newSource)
        #expect(try await state.vault.storedPlaintext(entry) == Data(contentsOf: state.newSource))
    }

    @Test func fullDatabaseAtCommitIsClean() async throws {
        let state = try await VaultWithFile()
        let source = try state.vault.makeSource("c.mov", length: 500 * TestVault.chunkSize)
        let store = try state.vault.open()
        try await store.stopDatabaseGrowth()
        await #expect(throws: StorageError.diskFull) { try await store.importFile(at: source) }
        try await state.expectClean(store)
        await store.close()

        let entry = try await state.vault.open().importFile(at: source)
        #expect(try await state.vault.storedPlaintext(entry) == Data(contentsOf: source))
    }

    @Test func lowSpaceIsRefusedUpFront() async throws {
        let state = try await VaultWithFile()
        let needed = Int64(try Data(contentsOf: state.newSource).count + 3 * ChunkCipher.overhead)
        let full = FaultyFileSystem(availableCapacity: needed - 1)
        let store = try state.vault.open(fileSystem: full)
        await #expect(throws: StorageError.diskFull) { try await store.importFile(at: state.newSource) }
        #expect(full.writeCount == 0)
        try await state.expectClean(store)
        await store.close()

        let sufficient = FaultyFileSystem(availableCapacity: needed)
        _ = try await state.vault.open(fileSystem: sufficient).importFile(at: state.newSource)
    }

    // MARK: Changes while the import runs

    /// After chunk 3 all is sealed and only the transaction is left.
    @Test(arguments: [2, 3])
    func cancellationIsClean(afterChunk chunk: Int64) async throws {
        let state = try await VaultWithFile()
        let store = try state.vault.open()
        await #expect(throws: CancellationError.self) {
            try await store.importFile(at: state.newSource) { sealedBytes in
                if state.chunkCount(sealedBytes) == chunk { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        try await state.expectClean(store)
    }

    @Test(arguments: [1, 3])
    func closingStopsImport(afterChunk chunk: Int64) async throws {
        let state = try await VaultWithFile()
        let store = try state.vault.open()
        let thread = ImportThread()
        await #expect(throws: StorageError.closed) {
            try await withTaskExecutorPreference(thread) {
                try await store.importFile(at: state.newSource) { sealedBytes in
                    if state.chunkCount(sealedBytes) == chunk { thread.wait { await store.close() } }
                }
            }
        }
        #expect(try state.vault.names(in: "staging").isEmpty)
        try await state.expectClean(state.vault.open())
    }

    @Test(arguments: [1, 5000])
    func changedSourceIsRefused(appendedBytes: Int) async throws {
        let state = try await VaultWithFile()
        let store = try state.vault.open()
        await #expect(throws: StorageError.sourceChanged) {
            try await store.importFile(at: state.newSource) { sealedBytes in
                guard state.chunkCount(sealedBytes) == 1 else { return }
                do {
                    let file = try FileHandle(forWritingTo: state.newSource)
                    try file.seekToEnd()
                    try file.write(contentsOf: Data(count: appendedBytes))
                    try file.close()
                } catch {
                    Issue.record(error)
                }
            }
        }
        try await state.expectClean(store)
    }

    @Test func sourceRewrittenWithSameSizeIsRefused() async throws {
        let state = try await VaultWithFile()
        let store = try state.vault.open()
        await #expect(throws: StorageError.sourceChanged) {
            try await store.importFile(at: state.newSource) { sealedBytes in
                guard state.chunkCount(sealedBytes) == 3 else { return }
                do {
                    let file = try FileHandle(forWritingTo: state.newSource)
                    try file.write(contentsOf: Data(count: 10))
                    try file.close()
                } catch {
                    Issue.record(error)
                }
            }
        }
        try await state.expectClean(store)
    }

    /// The app deletes the original after the import, so it must not be another file than the imported one.
    @Test func sourceReplacedWithSameSizeAndDateIsRefused() async throws {
        let state = try await VaultWithFile()
        let store = try state.vault.open()
        let replacement = try state.vault.makeSource("replacement.jpg", length: 2500)
        // Set on both, because `FileManager` does not keep whole nanoseconds.
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        for url in [state.newSource, replacement] {
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        }
        await #expect(throws: StorageError.sourceChanged) {
            try await store.importFile(at: state.newSource) { sealedBytes in
                guard state.chunkCount(sealedBytes) == 1 else { return }
                #expect(rename(replacement.path, state.newSource.path) == 0)
            }
        }
        try await state.expectClean(store)
    }

    @Test func parentTrashedDuringImport() async throws {
        let state = try await VaultWithFile()
        let store = try state.vault.open()
        let folder = try await store.createFolder(named: "Smlouvy", in: nil)
        let thread = ImportThread()
        await #expect(throws: StorageError.itemNotFound) {
            try await withTaskExecutorPreference(thread) {
                try await store.importFile(at: state.newSource, into: folder.id) { sealedBytes in
                    if state.chunkCount(sealedBytes) == 1 { thread.wait { try await store.trash(folder.id) } }
                }
            }
        }
        // The folder has its own entry; nothing else may have been added.
        #expect(try state.vault.query("SELECT count(*) FROM entries") == [[.int(2)]])
        #expect(try state.vault.query("SELECT file_id FROM contents") == [[.text(state.file.id.hex)]])
        #expect(try state.vault.query("SELECT count(*) FROM outbox") == [[.int(2)]])
        #expect(try state.vault.names(in: "chunks") == [state.file.id.hex])
        #expect(try state.vault.names(in: "staging").isEmpty)
    }

    // MARK: Killed process

    #if os(macOS)
    @Test func killedProcessLeavesConsistentVault() async throws {
        let state = try await VaultWithFile()
        let source = try state.vault.makeSource("c.mov", length: 300 * TestVault.chunkSize)
        let (root, path) = (state.vault.root.path, source.path)
        await #expect(processExitsWith: .signal(SIGKILL)) { [root = root as String, path = path as String] in
            let url = URL(filePath: root)
            let header = try #require(try VaultStore.storedHeader(at: url))
            let store = try VaultStore.open(
                at: url, vaultKey: header.unlock(password: TestVault.password),
                configuration: TestVault.configuration,
                environment: StorageEnvironment(chunkSize: TestVault.chunkSize))
            _ = try await store.importFile(at: URL(filePath: path)) { sealedBytes in
                guard sealedBytes == Int64(150 * (TestVault.chunkSize + ChunkCipher.overhead)) else { return }
                kill(getpid(), SIGKILL)
                // The signal may be delivered a moment later.
                while true { sleep(1) }
            }
        }
        // The child was really killed in the middle.
        let staging = try #require(try state.vault.names(in: "staging").first)
        #expect(try state.vault.names(in: "staging/\(staging)").count == 150)

        let store = try state.vault.open()
        try await state.expectClean(store)
        let entry = try await store.importFile(at: source)
        #expect(try await state.vault.storedPlaintext(entry) == Data(contentsOf: source))
    }
    #endif
}

// MARK: - Helpers

/// A closed vault with one file, and a source of three chunks to import.
private struct VaultWithFile {
    let vault: TestVault
    let file: CatalogEntry
    let newSource: URL
    private let content: Data
    private let before: TestVault.Snapshot

    init() async throws {
        vault = try TestVault()
        let source = try vault.makeSource("a.pdf", length: 1500)
        content = try Data(contentsOf: source)
        newSource = try vault.makeSource("b.jpg", length: 2500)
        let store = try vault.create()
        file = try await store.importFile(at: source)
        await store.close()
        before = try vault.snapshot()
    }

    /// No trace of the import on the disk or in memory, and the earlier file still reads.
    func expectClean(_ store: VaultStore) async throws {
        #expect(try vault.snapshot() == before)
        #expect(before.staging.isEmpty)
        #expect(try await store.children(of: nil).map(\.id) == [file.id])
        #expect(try await vault.storedPlaintext(file) == content)
    }

    /// The number of chunks of `newSource` stored when `progress` reports this value.
    func chunkCount(_ sealedBytes: Int64) -> Int64 {
        let size = Int64(TestVault.chunkSize + ChunkCipher.overhead)
        return (sealedBytes + size - 1) / size
    }
}

extension VaultStore {
    /// From now on the database behaves as on a full disk.
    fileprivate func stopDatabaseGrowth() throws {
        // SQLite raises the limit to the current number of pages.
        try openDatabase().run("PRAGMA max_page_count = 1")
    }

    fileprivate func trash(_ id: FileID) throws {
        var stored = try storedEntry(id)
        stored.entry.trashedAt = now()
        try save([stored]) { _ in }
    }
}

extension Result where Failure == any Error {
    fileprivate init(_ body: () async throws -> Success) async {
        do {
            self = .success(try await body())
        } catch {
            self = .failure(error)
        }
    }
}

/// Runs an import on a thread of its own, so that its synchronous `progress` can wait for asynchronous work.
///
/// That work needs a thread of the cooperative pool, so waiting on one of them hangs on a machine with few cores.
private final class ImportThread: TaskExecutor {
    private let queue = DispatchQueue(label: "ImportInterruptionTests.import")

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        queue.async { job.runSynchronously(on: self.asUnownedTaskExecutor()) }
    }

    /// Holds the import until the work ends. To be called only from `progress` of an import on this thread.
    func wait(for work: @escaping @Sendable () async throws -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        let done = DispatchSemaphore(value: 0)
        // A detached task does not inherit the executor, so it runs on the pool.
        Task.detached {
            do { try await work() } catch { Issue.record(error) }
            done.signal()
        }
        done.wait()
    }
}
