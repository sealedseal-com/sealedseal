import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

@Suite struct StatusTests {
    /// The two numbers the app shows as "local of total".
    private static func shownUsage(of store: VaultStore) async throws -> (Int64, Int64) {
        let usage = try await store.usage()
        return (usage.vaultBytes, usage.readableLocalBytes)
    }

    @Test func countsChunksAndBytes() async throws {
        let vault = try TestVault()
        let store = try vault.create()
        #expect(try await Self.shownUsage(of: store) == (0, 0))
        let folder = try await store.createFolder(named: "Folder", in: nil)
        let file = try await store.importFile(at: vault.makeSource("a.txt", length: 2500), into: folder.id)
        let empty = try await store.importFile(at: vault.makeSource("empty.txt", length: 0))
        #expect(try await store.chunkCounts(of: file.id) == (3, 3))
        #expect(try await store.chunkCounts(of: empty.id) == (1, 1))
        #expect(try await Self.shownUsage(of: store) == (2500, 2500))
        await #expect(throws: StorageError.itemNotFound) { _ = try await store.chunkCounts(of: folder.id) }

        try FileManager.default.removeItem(at: vault.root.appending(path: "chunks/\(file.id.hex)/1"))
        #expect(try await store.chunkCounts(of: file.id) == (2, 3))
        try await store.moveToTrash(folder.id)
        #expect(try await Self.shownUsage(of: store) == (2500, 2500))
        try await store.deletePermanently(folder.id)
        #expect(try await Self.shownUsage(of: store) == (0, 0))
        await store.close()
        await #expect(throws: StorageError.closed) { _ = try await store.usage() }
        await #expect(throws: StorageError.closed) { _ = try await store.chunkCounts(of: empty.id) }
    }

    // MARK: Table of states

    @Test(arguments: StatusRow.all) func statusFollowsTable(_ row: StatusRow) async throws {
        for isInFolder in [false, true] {
            let device = try StatusDevice()
            if row.isSynchronized { try await device.sync.bindAccount("account") }
            let folder = try await device.store.createFolder(named: "A", in: nil)
            let file = try await row.make(device, folder.id)
            let transfers = row.running.map { [file: $0] } ?? [:]
            #expect(try await device.store.status(of: file, transfers: transfers) == row.status)
            guard isInFolder else { continue }
            if row.isShownByFolder { try await device.store.markUploaded(device.importFile("z.jpg", into: folder.id)) }
            #expect(
                try await device.store.status(of: folder.id, transfers: transfers).state
                    == row.folderState ?? row.status.state)
        }
    }

    @Test func trashedFilesDoNotCount() async throws {
        let device = try StatusDevice()
        let folder = try await device.store.createFolder(named: "A", in: nil)
        let inner = try await device.store.createFolder(named: "B", in: folder.id)
        #expect(try await device.store.status(of: folder.id).state == .onDevice)
        try await device.store.markUploaded(device.importFile("a.jpg", into: folder.id))
        let waiting = try await device.importFile("b.jpg", into: folder.id)
        _ = try await device.importFile("c.jpg", into: inner.id)
        try await device.store.moveToTrash(waiting)
        #expect(try await device.store.status(of: folder.id).state == .onlyOnThisDevice)
        try await device.store.moveToTrash(inner.id)
        #expect(try await device.store.status(of: folder.id).state == .onDevice)
        #expect(try await device.store.status(of: inner.id).state == .onlyOnThisDevice)
    }

    /// The percentage of a folder is over all its files, not only over the running one.
    @Test func folderAddsUpTransfers() async throws {
        let device = try StatusDevice()
        let folder = try await device.store.createFolder(named: "A", in: nil)
        let first = try await device.importFile("a.jpg", into: folder.id)
        let second = try await device.importFile("b.jpg", into: folder.id)
        for index in 0..<5 { try await device.sync.confirmChunk(index, of: first) }
        // Everything is sent, only the confirmation is missing.
        try await device.sync.bindAccount("account")
        #expect(try await device.store.status(of: first, transfers: [first: 0]).state == .finishing)
        #expect(try await device.store.status(of: first).state == .finishing)
        #expect(try await device.store.status(of: folder.id, transfers: [first: 0]).state == .uploading(percent: 50))
        #expect(try await device.store.status(of: folder.id).state == .waitingForUpload)
        #expect(
            try await device.store.status(of: folder.id, transfers: [first: 0, second: 0]).state
                == .uploading(percent: 50))
    }

    /// The icon must tell the truth, so only what moves in the direction of the state counts.
    @Test func itemMovesOnlyWithItsTransfer() async throws {
        let device = try StatusDevice()
        try await device.sync.bindAccount("account")
        let folder = try await device.store.createFolder(named: "A", in: nil)
        let inner = try await device.store.createFolder(named: "B", in: folder.id)
        let received = try await device.receiveFile(content: 1, into: inner.id)
        try await device.store.setMode(.alwaysOffline, of: received)
        let forWiFi = try await device.store.importFile(at: device.vault.makeSource("w.pdf", length: 3000), into: nil)
            .id
        for transfers in [[:], [forWiFi: 0.5]] {
            let status = try await device.store.status(of: forWiFi, transfers: transfers, waitingForWiFi: [forWiFi])
            #expect(status.state == .waitingForWiFi && status.isWaitingForUpload)
        }
        func expect(
            _ isMoving: Bool, _ ids: [FileID], transfers: [FileID: Double], moving: Set<FileID>,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            for id in ids {
                let status = try await device.store.status(of: id, transfers: transfers, moving: moving)
                #expect(status.isMoving == isMoving, "\(status.state)", sourceLocation: sourceLocation)
            }
        }
        let folders = [folder.id, inner.id]
        // It waits for its turn, stands and moves.
        try await expect(false, folders + [received], transfers: [:], moving: [])
        try await expect(false, folders + [received], transfers: [received: 0.5], moving: [])
        try await expect(true, folders + [received], transfers: [received: 0.5], moving: [received])

        // The folder speaks of the upload now, which only waits.
        let sent = try await device.importFile("a.jpg", into: inner.id)
        #expect(try await device.store.status(of: folder.id).state == .waitingForUpload)
        try await expect(false, folders + [sent], transfers: [received: 0.5], moving: [received])
        // Or stands, while the download goes on.
        try await expect(false, folders + [sent], transfers: [received: 0.5, sent: 0.5], moving: [received])
        try await expect(true, folders + [sent], transfers: [sent: 0.5], moving: [sent])
        for index in 0..<5 { try await device.sync.confirmChunk(index, of: sent) }
        try await device.store.markUploaded(sent)
        try await expect(false, [sent], transfers: [:], moving: [sent])
    }

    /// What iCloud has of a file from another device is a share of the whole folder and never completes anything.
    @Test func uploadOfOtherDeviceIsShown() async throws {
        let device = try StatusDevice()
        try await device.sync.bindAccount("account")
        let folder = try await device.store.createFolder(named: "A", in: nil)
        try await device.store.markUploaded(device.importFile("a.jpg", into: folder.id))
        let file = try await device.receiveFile(content: 0, into: folder.id)
        try await device.store.setMode(.alwaysOffline, of: file)
        let found = try await device.store.uploadsElsewhere(shown: [folder.id])
        #expect(found.map(\.id) == [file] && found.allSatisfy(\.isShown) && found.first?.chunkCount == 5)
        #expect(try await device.store.uploadsElsewhere(shown: []).map(\.isShown) == [false])
        let bytes = try #require(found.first).bytes(of: [0, 4])
        #expect(bytes == 1986)

        func states(_ bytes: Int64?, moving: Set<FileID> = []) async throws -> [ItemStatus] {
            var statuses: [ItemStatus] = []
            for id in [file, folder.id] {
                let elsewhere = bytes.map { [file: $0] } ?? [:]
                statuses.append(try await device.store.status(of: id, moving: moving, elsewhere: elsewhere))
            }
            return statuses
        }
        #expect(try await states(nil).map(\.state) == [.notUploadedYet, .notUploadedYet])
        // 1986 of 5145, and 5145 more of 10,290.
        let some = try await states(bytes, moving: [file])
        #expect(some.map(\.state) == [.uploadingElsewhere(percent: 38), .uploadingElsewhere(percent: 69)])
        #expect(some.allSatisfy(\.isMoving) && some[0].isKept)
        #expect(try await states(bytes).allSatisfy { !$0.isMoving })
        let whole = try await states(5145).map(\.state)
        #expect(whole == [.uploadingElsewhere(percent: 99), .uploadingElsewhere(percent: 99)])
        #expect(try await states(1)[0].state == .uploadingElsewhere(percent: 1))
        #expect(try device.vault.query("SELECT 1 FROM downloads").isEmpty)

        // An upload of this device goes first.
        _ = try await device.importFile("b.jpg", into: folder.id)
        #expect(try await states(bytes)[1].state == .waitingForUpload)
        #expect(try await device.store.uploadsElsewhere(shown: [folder.id]).count == 1)
        try await device.store.moveToTrash(folder.id)
        #expect(try await device.store.uploadsElsewhere(shown: [folder.id]).isEmpty)
    }

    /// By size: the last of the 5 chunks is smaller, and 4 chunks are not 80 percent.
    @Test func partCountsSizeOfLastChunk() async throws {
        let device = try StatusDevice()
        for (index, percent) in [(0, 20), (4, 18)] {
            let file = try await device.receiveFile(content: 1, into: nil)
            try await device.downloadForReader(index, of: file)
            #expect(try await device.store.status(of: file).state == .partial(percent: percent))
        }
    }

    /// Never 0 while something is here and never 100 while something is missing.
    @Test func partIsRoundedAwayFromBothEnds() async throws {
        let device = try StatusDevice()
        let chunkSize = TestVault.chunkSize
        let almost = try await device.importFile("almost.jpg", length: 400 * chunkSize + 1, into: nil)
        try await device.store.markUploaded(almost)
        try await device.loseChunk(400, of: almost)
        #expect(try await device.store.status(of: almost).state == .partial(percent: 99))

        let long = try await device.receiveFile(content: 1, length: 400 * chunkSize, into: nil)
        try await device.downloadForReader(0, size: chunkSize, of: long)
        #expect(try await device.store.status(of: long).state == .partial(percent: 1))
    }

    /// Over all its files, also those complete here or only in iCloud.
    @Test func folderShowsPartOverAllFiles() async throws {
        let device = try StatusDevice()
        let folder = try await device.store.createFolder(named: "A", in: nil)
        let inner = try await device.store.createFolder(named: "B", in: folder.id)
        try await device.store.markUploaded(device.importFile("a.jpg", length: 3000, into: folder.id))
        _ = try await device.receiveFile(content: 1, length: 9000, into: inner.id)
        // 3087 of 12,348 sealed bytes.
        #expect(try await device.store.status(of: folder.id).state == .partial(percent: 25))
        #expect(try await device.store.status(of: inner.id).state == .inCloudOnly)
    }

    /// A folder with a part of every file reads the most.
    @Test func statusOfLargeFolderIsFast() async throws {
        let device = try StatusDevice()
        let folder = try await device.store.createFolder(named: "A", in: nil)
        try await device.store.addDownloadedFiles(count: 10_000, chunksEach: 5, chunkBytes: 1000, into: folder.id)
        for state in [ItemState.onDevice, .partial(percent: 75)] {
            if state != .onDevice {
                _ = try device.vault.query("UPDATE entries SET cloud_content = 1")
                _ = try device.vault.query("DELETE FROM chunks WHERE idx = 2")
            }
            let clock = ContinuousClock()
            var times: [Duration] = []
            for _ in 0..<5 {
                let start = clock.now
                let found = try await device.store.status(of: folder.id).state
                #expect(found == state)
                times.append(clock.now - start)
            }
            let best = try #require(times.min())
            print("Status of a folder with 10,000 files, \(state): \(best)")
            // The goal is 100 ms, which a debug build meets when nothing else runs. Next to other tests it takes longer.
            #expect(best < .seconds(1))
        }
    }

    /// The total in the sidebar is asked for again and again while content is being transferred.
    @Test func usageOfLargeVaultIsFast() async throws {
        let device = try StatusDevice()
        let folder = try await device.store.createFolder(named: "A", in: nil)
        try await device.store.addDownloadedFiles(count: 10_000, chunksEach: 5, chunkBytes: 1000, into: folder.id)
        try await device.store.setMode(.alwaysOffline, of: folder.id)
        let clock = ContinuousClock()
        var times: [Duration] = []
        for _ in 0..<5 {
            let start = clock.now
            #expect(try await device.store.usage().offlineBytes == 50_000_000)
            times.append(clock.now - start)
        }
        let best = try #require(times.min())
        print("Usage of a vault with 10,000 files: \(best)")
        // Next to other tests it takes longer.
        #expect(best < .seconds(1))
    }
}

/// One row of the table in the plan of the sync, made from a real state of the storage.
struct StatusRow: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var isSynchronized = true
    let status: ItemStatus
    var running: Double?
    /// Whether a folder shows it also next to a file that is on the device.
    var isShownByFolder = true
    /// Of that folder, when it is not the same.
    var folderState: ItemState?
    let make: @Sendable (StatusDevice, _ folder: FileID) async throws -> FileID

    /// The files have 5 chunks: 4 with 1053 sealed bytes and one with 933, together 5145.
    static let all = [
        StatusRow(testDescription: "1 missing", status: .init(state: .missing), running: 0.5) {
            let file = try await $0.importFile("a.jpg", into: $1)
            for index in 0..<3 { try await $0.sync.confirmChunk(index, of: file) }
            try await $0.loseChunk(4, of: file)
            return file
        },
        StatusRow(
            testDescription: "2 uploading", status: .init(state: .uploading(percent: 45)), running: 0.2,
            folderState: .uploading(percent: 72)
        ) {
            let file = try await $0.importFile("a.jpg", into: $1)
            for index in 0..<2 { try await $0.sync.confirmChunk(index, of: file) }
            return file
        },
        StatusRow(testDescription: "3 waiting", status: .init(state: .waitingForUpload)) {
            try await $0.importFile("a.jpg", into: $1)
        },
        StatusRow(
            testDescription: "4 only here", isSynchronized: false, status: .init(state: .onlyOnThisDevice)
        ) { try await $0.importFile("a.jpg", into: $1) },
        StatusRow(testDescription: "5 not uploaded yet", status: .init(state: .notUploadedYet)) {
            try await $0.receiveFile(content: 0, into: $1)
        },
        StatusRow(
            testDescription: "5 without sync", isSynchronized: false,
            status: .init(state: .notUploadedYet)
        ) { try await $0.receiveFile(content: 0, into: $1) },
        StatusRow(
            testDescription: "6 downloading", status: .init(state: .downloading(percent: 51)), running: 0.5,
            folderState: .downloading(percent: 75)
        ) {
            let file = try await $0.receiveFile(content: 1, into: $1)
            try await $0.download(0..<2, of: file)
            return file
        },
        StatusRow(
            testDescription: "6 waiting for download", status: .offline(.downloading(percent: 0)),
            folderState: .downloading(percent: 50)
        ) {
            let file = try await $0.receiveFile(content: 1, into: $1)
            try await $0.store.setMode(.alwaysOffline, of: file)
            return file
        },
        StatusRow(testDescription: "7 pinned", status: .offline(.onDevice), isShownByFolder: false) {
            let file = try await $0.importFile("a.jpg", into: $1)
            try await $0.store.markUploaded(file)
            try await $0.store.setMode(.alwaysOffline, of: file)
            return file
        },
        StatusRow(testDescription: "8 on device", status: .init(state: .onDevice), isShownByFolder: false) {
            let file = try await $0.receiveFile(content: 1, into: $1)
            try await $0.download(0..<5, of: file)
            return file
        },
        StatusRow(
            testDescription: "9 partial", status: .init(state: .partial(percent: 79)),
            folderState: .partial(percent: 89)
        ) {
            let file = try await $0.importFile("a.jpg", into: $1)
            try await $0.store.markUploaded(file)
            try await $0.loseChunk(3, of: file)
            return file
        },
        StatusRow(
            testDescription: "10 in iCloud only", status: .init(state: .inCloudOnly), isShownByFolder: false
        ) { try await $0.receiveFile(content: 1, into: $1) },
    ]
}

struct StatusDevice: Sendable {
    private static let length = 5000

    let vault: TestVault
    let store: VaultStore
    let sync: SyncStore

    init() throws {
        vault = try TestVault()
        store = try vault.create()
        sync = try SyncStore(root: vault.root)
    }

    func importFile(_ name: String, length: Int = Self.length, into folder: FileID?) async throws -> FileID {
        try await store.importFile(at: vault.makeSource(name, length: length), into: folder).id
    }

    /// An entry made on another device.
    func receiveFile(content: Int, length: Int = Self.length, into folder: FileID?) async throws -> FileID {
        let entry = CatalogEntry(
            id: FileID(), parentID: folder, name: "received.jpg", kind: .photo,
            layout: ChunkLayout(chunkSize: TestVault.chunkSize, plaintextLength: Int64(length)),
            createdAt: Date(), modifiedAt: Date())
        let name = VaultStore.newRecordName()
        let sealed = try CatalogCipher(vaultKey: vault.vaultKey).seal(entry, recordName: name)
        let received = ReceivedEntry(name: name, sealed: sealed, content: content, systemFields: Data([1]))
        try await sync.receive(ReceivedPage(changes: .catalog(entries: [received], header: nil), token: Data([1])))
        #expect(try await store.applyInbox().added == [entry.id])
        return entry.id
    }

    /// Chunks that were not checked yet, so their content does not matter.
    func download(_ indexes: Range<Int>, of file: FileID) async throws {
        #expect(try await store.requestDownload(of: file, priority: .opened))
        for index in indexes {
            let size = (index == 4 ? 904 : 1024) + ChunkCipher.overhead
            try await sync.storeDownloaded(vault.makeDownload(Data(count: size)), index: index, of: file)
        }
    }

    /// As a viewer does, so the other chunks do not wait for a download.
    func downloadForReader(_ index: Int, size: Int? = nil, of file: FileID) async throws {
        let size = (size ?? (index == 4 ? 904 : 1024)) + ChunkCipher.overhead
        try await store.storeRequested(vault.makeDownload(Data(count: size)), index: index, of: file)
    }

    /// The status of the file must show it at once, that of the folder after the file was opened.
    func loseChunk(_ index: Int, of file: FileID) async throws {
        try FileManager.default.removeItem(at: vault.root.appending(path: "chunks/\(file.hex)/\(index)"))
        let state = try await store.status(of: file).state
        let isPartial = if case .partial = state { true } else { false }
        #expect(state == .missing || isPartial)
        _ = try await store.openContent(file)
    }
}
