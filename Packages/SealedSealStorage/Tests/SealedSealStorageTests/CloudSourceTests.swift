import Foundation
import SealedSealCore
import Synchronization
import Testing

@testable import SealedSealStorage

/// Sources that are only in the cloud, with a made-up cloud. Real cloud folders are never touched.
@Suite(.timeLimit(.minutes(5))) struct CloudSourceTests {
    private let vault: TestVault
    private let source: URL
    private let before: TestVault.Snapshot

    init() async throws {
        vault = try TestVault()
        source = try vault.makeSource("a.txt", length: 2500)
        await (try vault.create()).close()
        before = try vault.snapshot()
    }

    private func expectNothingAdded(to store: VaultStore) async throws {
        #expect(try await store.children(of: nil).isEmpty)
        #expect(try vault.snapshot() == before)
    }

    @Test func fileChangedByItsDownloadIsImported() async throws {
        let content = try Data(contentsOf: source)
        let downloadedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let cloud = FakeCloud { [source] onDownload in
            onDownload(0.5)
            // Another inode and modification time, as after the download by a cloud service.
            let copy = source.appendingPathExtension("part")
            try content.write(to: copy)
            try FileManager.default.setAttributes([.modificationDate: downloadedAt], ofItemAtPath: copy.path)
            #expect(rename(copy.path, source.path) == 0)
        }
        let phases = Mutex<[ImportPhase]>([])
        let entry = try await vault.open(sourceAccess: cloud).importFile(at: source) { _ in
            // The source is protected until all of it is sealed.
            #expect(cloud.endCount == 0)
        } phase: { phase in
            phases.withLock { $0.append(phase) }
        }
        #expect(try await vault.storedPlaintext(entry) == content)
        #expect(entry.originalDate == downloadedAt)
        #expect(phases.withLock { $0 } == [.downloading(nil), .downloading(0.5), .sealing(sourceBytes: 2500)])
        #expect(cloud.endCount == 1)
    }

    @Test func thumbnailIsMadeOfDownloadedFile() async throws {
        let cloud = FakeCloud { _ in }
        let renderer = FakeRenderer {
            #expect(cloud.beginCount == 1)
            #expect(cloud.endCount == 0)
            return Data("thumbnail".utf8)
        }
        let store = try vault.open(sourceAccess: cloud, thumbnails: renderer)
        let entry = try await store.importFile(at: source)
        #expect(try await store.thumbnail(of: entry.id) == Data("thumbnail".utf8))
    }

    @Test func fileOnDeviceIsNotDownloaded() async throws {
        let phases = Mutex<[ImportPhase]>([])
        _ = try await vault.open().importFile(at: source) { _ in
        } phase: { phase in
            phases.withLock { $0.append(phase) }
        }
        #expect(phases.withLock { $0 } == [.sealing(sourceBytes: 2500)])
    }

    @Test func changeAfterDownloadIsRefused() async throws {
        let cloud = FakeCloud { _ in }
        let store = try vault.open(sourceAccess: cloud)
        await #expect(throws: StorageError.sourceChanged) {
            try await store.importFile(at: source) { sealedBytes in
                guard sealedBytes == 1053 else { return }
                #expect(throws: Never.self) { try Data(count: 2500).write(to: source) }
            }
        }
        #expect(cloud.endCount == 1)
        try await expectNothingAdded(to: store)
    }

    /// The app may delete the file at the chosen place after the import, so it must be the imported one.
    @Test(arguments: [true, false]) func sourceMovedDuringDownloadIsRefused(isReplaced: Bool) async throws {
        let moved = source.deletingLastPathComponent().appending(path: "moved.txt")
        let cloud = FakeCloud(movedTo: moved) { [source] _ in
            try FileManager.default.moveItem(at: source, to: moved)
            if isReplaced { try Data(count: 2500).write(to: source) }
        }
        let store = try vault.open(sourceAccess: cloud)
        await #expect(throws: StorageError.sourceChanged) { try await store.importFile(at: source) }
        #expect(cloud.endCount == 1)
        try await expectNothingAdded(to: store)
    }

    @Test func failedDownloadHasItsOwnError() async throws {
        let offline = NSError(domain: NSCocoaErrorDomain, code: 256, userInfo: [NSFilePathErrorKey: source.path])
        let full = NSError(
            domain: NSCocoaErrorDomain, code: 256,
            userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))])
        // What the system says when the app of the service does not run, with a text of the service.
        let notRunning = NSError(
            domain: "NSFileProviderErrorDomain", code: -1004,
            userInfo: [NSLocalizedFailureReasonErrorKey: "The made-up service cannot open \(source.path)."])
        for (error, isInCloud, expected) in [
            (offline, true, StorageError.sourceDownloadFailed), (full, true, .diskFull),
            (notRunning, true, .sourceDownloadFailed),
            (offline, false, .sourceUnreadable),
        ] {
            let store = try vault.open(sourceAccess: FakeCloud(isInCloud: isInCloud) { _ in throw error })
            await #expect(throws: expected) { try await store.importFile(at: source) }
            try await expectNothingAdded(to: store)
            await store.close()
        }
    }

    @Test(arguments: [true, false]) func waitingForDownloadEnds(byClosing: Bool) async throws {
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let cloud = FakeCloud { _ in
            start.yield()
            try await Task.sleep(for: .seconds(600))
        }
        let store = try vault.open(sourceAccess: cloud)
        let importing = Task { try await store.importFile(at: source) }
        for await _ in started { break }
        // The vault can be used meanwhile.
        #expect(try await store.children(of: nil).isEmpty)
        if byClosing {
            await store.close()
            await #expect(throws: StorageError.closed) { try await importing.value }
        } else {
            importing.cancel()
            await #expect(throws: CancellationError.self) { try await importing.value }
        }
        #expect(cloud.endCount == 0)
        try await expectNothingAdded(to: byClosing ? vault.open() : store)
    }

    /// The download has just finished, so the access was granted and has to be given back.
    @Test func closingAtEndOfDownloadEndsAccess() async throws {
        let opened = Mutex<VaultStore?>(nil)
        let cloud = FakeCloud { _ in await opened.withLock { $0 }?.close() }
        let store = try vault.open(sourceAccess: cloud)
        opened.withLock { $0 = store }
        await #expect(throws: StorageError.closed) { try await store.importFile(at: source) }
        #expect(cloud.endCount == 1)
    }

    @Test func freeSpaceCountsWithDownload() async throws {
        let sealed = Int64(2500 + 3 * ChunkCipher.overhead)
        for (capacity, isEnough) in [(sealed + 2499, false), (sealed + 2500, true)] {
            let cloud = FakeCloud { _ in }
            let store = try vault.open(
                fileSystem: FaultyFileSystem(availableCapacity: capacity), sourceAccess: cloud)
            if isEnough {
                _ = try await store.importFile(at: source)
            } else {
                await #expect(throws: StorageError.diskFull) { try await store.importFile(at: source) }
            }
            #expect(cloud.beginCount == (isEnough ? 1 : 0))
            await store.close()
        }
    }

    // MARK: The system

    @Test func otherProgramsWaitUntilEnd() async throws {
        let access = try await CoordinatedAccess().begin(source) { _ in }
        #expect(access.url.lastPathComponent == source.lastPathComponent)
        let isEnded = Atomic(false)
        let writing = Task.detached { [source] in
            await withCheckedContinuation { continuation in
                NSFileCoordinator().coordinate(with: [.writingIntent(with: source)], queue: OperationQueue()) { error in
                    #expect(error == nil && isEnded.load(ordering: .acquiring))
                    continuation.resume()
                }
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        isEnded.store(true, ordering: .releasing)
        access.end()
        await writing.value
    }

    @Test func waitingForOtherProgramCanBeCancelled() async throws {
        let written = DispatchSemaphore(value: 0)
        await withCheckedContinuation { continuation in
            NSFileCoordinator().coordinate(with: [.writingIntent(with: source)], queue: OperationQueue()) { _ in
                continuation.resume()
                written.wait()
            }
        }
        let waiting = Task { try await CoordinatedAccess().begin(source) { _ in } }
        try await Task.sleep(for: .milliseconds(200))
        waiting.cancel()
        await #expect(throws: CancellationError.self) { try await waiting.value }
        written.signal()
        // A cancelled request leaves nothing that would block the next one.
        try await CoordinatedAccess().begin(source) { _ in }.end()
    }

    #if os(macOS)
    @Test func publishedProgressIsFollowed() async throws {
        let (values, continuation) = AsyncStream.makeStream(of: Double.self)
        let progress = Progress(totalUnitCount: 4)
        progress.kind = .file
        progress.fileURL = source
        progress.fileOperationKind = .downloading
        progress.completedUnitCount = 1
        progress.publish()
        defer { progress.unpublish() }
        let observer = DownloadObserver(of: source) { continuation.yield($0) }
        defer { observer.stop() }
        for await value in values {
            if value == 0.25 { progress.completedUnitCount = 3 }
            if value == 0.75 { break }
        }
    }
    #endif
}

/// `download` replaces the work of the cloud service; what it throws is the failure of the download.
private final class FakeCloud: SourceAccess {
    private let isInCloud: Bool
    private let movedTo: URL?
    private let download: @Sendable (@Sendable (Double) -> Void) async throws -> Void
    private let begins = Atomic(0)
    private let ends = Atomic(0)

    init(
        isInCloud: Bool = true, movedTo: URL? = nil,
        download: @escaping @Sendable (@Sendable (Double) -> Void) async throws -> Void
    ) {
        self.isInCloud = isInCloud
        self.movedTo = movedTo
        self.download = download
    }

    var beginCount: Int { begins.load(ordering: .acquiring) }
    var endCount: Int { ends.load(ordering: .acquiring) }

    func isOnlyInCloud(_ source: URL) -> Bool { isInCloud }

    func begin(_ source: URL, onDownload: @escaping @Sendable (Double) -> Void) async throws -> AccessedSource {
        begins.add(1, ordering: .acquiringAndReleasing)
        try await download(onDownload)
        return AccessedSource(url: movedTo ?? source) { self.ends.add(1, ordering: .acquiringAndReleasing) }
    }
}
