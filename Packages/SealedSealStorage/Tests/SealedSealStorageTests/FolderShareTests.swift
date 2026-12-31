import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

/// The percentage of a folder is a share of all its live files, so a finished one does not take it back (#243).
@Suite struct FolderShareTests {
    private let device: StatusDevice
    private let folder: FileID

    init() async throws {
        device = try StatusDevice()
        try await device.sync.bindAccount("account")
        folder = try await device.store.createFolder(named: "A", in: nil).id
    }

    private func state(of id: FileID? = nil, _ transfers: [FileID: Double] = [:]) async throws -> ItemState {
        try await device.store.status(of: id ?? folder, transfers: transfers).state
    }

    private func confirm(_ chunks: Range<Int>, of file: FileID) async throws {
        for index in chunks { try await device.sync.confirmChunk(index, of: file) }
    }

    // MARK: Uploading

    /// The report: a large file is finished while a smaller one has only begun.
    @Test func finishedUploadStaysInShare() async throws {
        let first = try await device.importFile("a1.mp4", length: 23_000, into: folder)
        let second = try await device.importFile("a2.mp4", length: 19_000, into: folder)
        try await confirm(0..<23, of: first)
        try await confirm(0..<1, of: second)
        // 23,667 + 1053 of 43,218 sealed bytes.
        #expect(try await state([first: 0, second: 0.5]) == .uploading(percent: 58))
        try await device.store.markUploaded(first)
        #expect(try await state([second: 0.5]) == .uploading(percent: 58))
        // The sync may still report the finished file, and a chunk that was confirmed a moment ago.
        #expect(try await state([first: 1, second: 0.5]) == .uploading(percent: 58))
    }

    /// The transfers are read before the database, so a chunk can be in both. It must not count for the other files.
    @Test func chunkConfirmedMeanwhileCountsOnce() async throws {
        let first = try await device.importFile("a.jpg", into: folder)
        _ = try await device.importFile("b.jpg", into: folder)
        try await confirm(0..<5, of: first)
        #expect(try await state([first: 3]) == .uploading(percent: 50))
    }

    @Test func fileFinishedBeforeCounts() async throws {
        try await device.store.markUploaded(device.importFile("old.jpg", length: 15_000, into: folder))
        _ = try await device.receiveFile(content: 1, into: folder)
        let new = try await device.importFile("new.jpg", into: folder)
        // 15,435 here and in iCloud, 5145 only in iCloud, 0 of 5145.
        #expect(try await state([new: 0]) == .uploading(percent: 80))
        #expect(try await state(of: new, [new: 0]) == .uploading(percent: 0))
    }

    @Test func uploadsInSubfoldersCountButNotInTrash() async throws {
        let inner = try await device.store.createFolder(named: "B", in: folder)
        try await device.store.markUploaded(device.importFile("a.jpg", into: inner.id))
        let running = try await device.importFile("b.jpg", into: folder)
        let trashed = try await device.importFile("c.jpg", length: 50_000, into: inner.id)
        #expect(try await state([running: 0]) == .uploading(percent: 8))
        try await device.store.moveToTrash(trashed)
        #expect(try await state([running: 0]) == .uploading(percent: 50))
        try await device.store.moveToTrash(inner.id)
        #expect(try await state([running: 0]) == .uploading(percent: 0))
    }

    /// An empty file has one chunk with only the overhead.
    @Test func emptyFileChangesNothing() async throws {
        try await device.store.markUploaded(device.importFile("empty.txt", length: 0, into: folder))
        let running = try await device.importFile("a.jpg", into: folder)
        #expect(try await state([running: 0]) == .uploading(percent: 0))
        try await confirm(0..<5, of: running)
        #expect(try await state([running: 0]) == .uploading(percent: 99))
    }

    @Test func fileWaitingOnAnotherDeviceIsNotUploaded() async throws {
        _ = try await device.receiveFile(content: 0, into: folder)
        let running = try await device.importFile("a.jpg", into: folder)
        try await confirm(0..<5, of: running)
        #expect(try await state([running: 0]) == .uploading(percent: 50))
        try await device.store.markUploaded(running)
        #expect(try await state() == .notUploadedYet)
    }

    /// Every file has its own chunks in iCloud, also when it was imported from the same source.
    @Test func contentImportedTwiceCountsTwice() async throws {
        let source = try device.vault.makeSource("a.jpg", length: 5000)
        let first = try await device.store.importFile(at: source, into: folder).id
        let second = try await device.store.importFile(at: source, into: folder).id
        try await device.store.markUploaded(first)
        #expect(try await state([second: 0]) == .uploading(percent: 50))
    }

    /// A check found that iCloud lacks one chunk, while the others are only there.
    @Test func chunksOnlyInCloudCountAsUploaded() async throws {
        let file = try await device.receiveFile(content: 1, into: folder)
        try await device.downloadForReader(0, of: file)
        _ = try device.vault.query("UPDATE contents SET uploaded = 0, checked = 1")
        _ = try device.vault.query("UPDATE chunks SET uploaded = 0")
        // 4092 of 5145.
        #expect(try await state([file: 0]) == .uploading(percent: 79))
        #expect(try await state(of: file, [file: 0]) == .uploading(percent: 0))
    }

    // MARK: Downloading

    @Test func finishedDownloadStaysInShare() async throws {
        let first = try await device.receiveFile(content: 1, into: folder)
        let second = try await device.receiveFile(content: 1, into: folder)
        try await device.download(0..<4, of: first)
        try await device.download(0..<1, of: second)
        // 4212 + 1053 of 10,290.
        #expect(try await state([second: 0]) == .downloading(percent: 51))
        try await device.download(4..<5, of: first)
        // 5145 + 1053.
        #expect(try await state([second: 0]) == .downloading(percent: 60))
        #expect(try await state(of: second, [second: 0]) == .downloading(percent: 20))
    }

    /// The other files of the folder stay in iCloud only, and the number goes on as the part on the device.
    @Test func downloadEndsInPartWithoutJump() async throws {
        let inner = try await device.store.createFolder(named: "B", in: folder)
        let file = try await device.receiveFile(content: 1, into: inner.id)
        _ = try await device.receiveFile(content: 1, length: 15_000, into: folder)
        try await device.download(0..<4, of: file)
        // 4212 + 933 of 20,580 when the last chunk is on the way as a whole.
        #expect(try await state([file: 1]) == .downloading(percent: 25))
        try await device.download(4..<5, of: file)
        #expect(try await state() == .partial(percent: 25))
    }
}
