import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

/// Permanent deletions between two devices of one synchronized vault.
@Suite struct TombstoneTests {
    private static let day: TimeInterval = 86_400

    private let vault: TestVault
    private let cloud = StubCloud()
    private let mac: Device
    private let phone: Device

    init() async throws {
        vault = try TestVault()
        await (try vault.create()).close()
        mac = try Device(vault, root: vault.root)
        phone = try Device(vault, root: vault.root.deletingLastPathComponent().appending(path: "Second"))
        for device in [mac, phone] { try await device.sync.bindAccount("account") }
    }

    // MARK: Received tombstones

    @Test func deletionRemovesCopyOnOtherDevice() async throws {
        let file = try await sharedFile()
        try await download(file, to: phone)
        let other = try await sharedFile("b.pdf")
        try await phone.store.setMode(.alwaysOffline, of: file.id)
        try await phone.store.setMode(.alwaysOffline, of: other.id)
        try await phone.sync.receive(
            ReceivedPage(changes: .thumbnails([file.id: Data([1]), other.id: Data([1])]), token: Data([1])))
        #expect(try await phone.store.status(of: file.id).state == .onDevice)
        #expect(try phone.rows("SELECT 1 FROM downloads").count == 1)

        for id in [file.id, other.id] { try await delete(id, on: mac) }
        try await cloud.fetch(phone)
        #expect(try await phone.store.applyInbox().deleted == [file.id, other.id])
        for table in ["contents", "chunks", "modes", "thumbnails", "downloads", "outbox"] {
            #expect(try phone.rows("SELECT 1 FROM \(table)").isEmpty, "\(table)")
        }
        #expect(!FileManager.default.fileExists(atPath: phone.root.appending(path: "chunks/\(file.id.hex)").path))
    }

    @Test func deletionBeatsUnsentRename() async throws {
        let file = try await sharedFile()
        _ = try await phone.store.rename(file.id, to: "b.pdf")
        try await delete(file.id, on: mac)
        try await cloud.sync(phone)
        await #expect(throws: StorageError.itemNotFound) { try await phone.store.item(file.id) }
        #expect(try phone.rows("SELECT 1 FROM outbox").isEmpty)
    }

    @Test func oldImportWithLostResponseStaysDeleted() async throws {
        let file = try await phone.store.importFile(at: vault.makeSource("a.pdf", length: 3000))
        try await cloud.send(phone, content: 0, losesResponse: true)
        try await cloud.sync(mac)
        try await delete(file.id, on: mac)
        try await cloud.sync(phone)
        #expect(try await phone.store.children(of: nil).isEmpty)
        #expect(try phone.rows("SELECT 1 FROM outbox WHERE kind = 'entry'").isEmpty)
        #expect(try await phone.sync.nextUpload() == nil)
    }

    @Test func newFileInDeletedFolderSurvives() async throws {
        let folder = try await sharedFolder("F")
        let source = try vault.makeSource("a.pdf", length: 3000)
        let file = try await phone.store.importFile(at: source, into: folder.id)
        try await delete(folder.id, on: mac)
        try await cloud.sync(phone)
        #expect(try await phone.store.children(of: nil).map(\.id) == [file.id])
        #expect(try await phone.store.openContent(file.id).read(0..<3000) == Data(contentsOf: source))
    }

    @Test func interruptedUploadDeletesItsChunks() async throws {
        let file = try await phone.store.importFile(at: vault.makeSource("a.pdf", length: 5000))
        try await cloud.send(phone, content: 0)
        for index in 0..<2 { try await phone.sync.confirmChunk(index, of: file.id) }
        try await cloud.sync(mac)
        try await delete(file.id, on: mac)
        try await cloud.sync(phone)
        #expect(try await removals(phone) == [file.id: 5])
        #expect(try vaultNames(phone).isEmpty)
    }

    @Test func readerOfDeletedFileEnds() async throws {
        let file = try await sharedFile()
        try await download(file, to: phone)
        let reader = try await phone.store.openContent(file.id)
        #expect(try reader.read(0..<10).count == 10)
        try await delete(file.id, on: mac)
        try await cloud.sync(phone)
        #expect(throws: StorageError.contentNotLocal(chunks: [0])) { try reader.read(0..<10) }
    }

    // MARK: Sending

    @Test(arguments: [true, false]) func chunksAreRemovedOnlyAfterConfirmation(_ losesResponse: Bool) async throws {
        let file = try await sharedFile()
        let name = try await mac.store.recordName(of: file.id)
        _ = try mac.rows("INSERT INTO thumbnails VALUES ('\(file.id.hex)', x'00')")
        try await mac.store.moveToTrash(file.id)
        try await mac.store.deletePermanently(file.id)
        #expect(try vaultNames(mac).isEmpty)
        #expect(try await removals(mac).isEmpty)
        #expect(try mac.rows("SELECT 1 FROM thumbnails").count == 1)

        #expect(try await cloud.sendDeletion(mac, losesResponse: losesResponse)?.records.map(\.content) == [1])
        if losesResponse {
            #expect(try await removals(mac).isEmpty)
            try await cloud.sync(mac)
        }
        #expect(try await removals(mac) == [file.id: 3])
        #expect(try mac.rows("SELECT 1 FROM thumbnails").isEmpty)
        #expect(try await mac.store.nextDeletion(limit: 200) == nil)

        try await mac.store.confirmContentRemoval(of: [file.id])
        // The echo of the tombstone must not cancel the message.
        try await cloud.fetch(mac, fromStart: true)
        _ = try await mac.store.applyInbox()
        try await cloud.send(mac, content: 2)
        #expect(try await removals(mac).isEmpty)
        #expect(await cloud.content(name) == 2)
        #expect(try mac.rows("SELECT cloud_content FROM entries") == [[.int(2)]])
    }

    @Test func smallFolderIsDeletedAtOnce() async throws {
        let folder = try await sharedLargeFolder(files: 50)
        try await mac.store.moveToTrash(folder.id)
        try await cloud.sync(mac)
        try await mac.store.deletePermanently(folder.id)
        _ = try await phone.store.rename(folder.id, to: "renamed")
        try await cloud.sync(phone)

        let request = try #require(try await cloud.sendDeletion(mac))
        #expect(request.isAtomic && request.records.count == 52)
        let observer = try await newDevice()
        #expect(try await observer.store.catalog().all.count == 52)
        // The rename is no restore, so the next cycle deletes everything.
        try await cloud.sync(mac)
        _ = try await cloud.sendDeletion(mac)
        try await cloud.sync(observer)
        #expect(try await observer.store.catalog().all.isEmpty)
    }

    /// Trashed and deleted offline, sent in parts. The second case is a server that refused all at once.
    @Test(arguments: [(500, 200), (120, 50)])
    func offlineTrashAndDeletionStartWithTrash(files: Int, limit: Int) async throws {
        let folder = try await sharedLargeFolder(files: files)
        let outside = try await sharedFolder("outside")
        // Its version in iCloud is not in the deleted folder.
        _ = try await mac.store.move(outside.id, into: folder.id)
        try await mac.store.moveToTrash(folder.id)
        try await mac.store.deletePermanently(folder.id)
        if files < 200 { #expect(try await mac.store.nextDeletion(limit: 200)?.isAtomic == true) }

        var requests = 0
        while let request = try await cloud.sendDeletion(mac, limit: limit) {
            requests += 1
            let all = try await newDevice().store
            let items = try await all.catalog().all.map(\.entry.id)
            var trashed = 0
            for id in items where try await all.catalog().isInTrash(id) { trashed += 1 }
            #expect(trashed == items.count, "live items after request \(requests)")
            #expect(request.isAtomic == (requests > 1))
            try #require(requests < 20)
        }
        #expect(requests == 1 + (files + 3 + limit - 1) / limit)
        #expect(try await removals(mac).count == files)
    }

    /// A request with a file and the folders above it, of which only the file is in conflict.
    @Test func conflictInLargeDeletionLeavesNoOrphan() async throws {
        var parent = try await sharedFolder("F")
        let folder = parent
        for number in 0..<6 { parent = try await mac.store.createFolder(named: "\(number)", in: parent.id) }
        let file = try await sharedFile(in: parent.id)
        try await syncBoth()
        try await mac.store.moveToTrash(folder.id)
        try await cloud.sync(mac)
        try await mac.store.deletePermanently(folder.id)
        _ = try await phone.store.rename(file.id, to: "renamed.pdf")
        try await cloud.sync(phone)

        #expect(try await cloud.sendDeletion(mac, limit: 4)?.records.count == 4)
        let observer = try await newDevice()
        #expect(try await observer.store.children(of: nil).isEmpty)
        #expect(try await observer.store.path(to: file.id).count == 7)
        // The next cycle knows the new version.
        try await cloud.sync(mac)
        for _ in 0..<2 { _ = try await cloud.sendDeletion(mac, limit: 4) }
        #expect(try await newDevice().store.catalog().all.isEmpty)
    }

    @Test func interruptedFolderDeletionIsFinishedElsewhere() async throws {
        let folder = try await sharedLargeFolder(files: 500)
        try await mac.store.moveToTrash(folder.id)
        try await cloud.sync(mac)
        try await mac.store.deletePermanently(folder.id)
        #expect(try await cloud.sendDeletion(mac)?.records.count == 200)

        try await cloud.sync(phone)
        #expect(try await phone.store.children(of: nil).isEmpty)
        #expect(try await phone.store.trash().map(\.id) == [folder.id])
        phone.clock.advance(by: 30 * Self.day)
        #expect(try await phone.store.expireTrash().deleted.count == 302)
        while try await cloud.sendDeletion(phone) != nil {}
        #expect(try await phone.store.catalog().all.isEmpty)
        #expect(try await removals(phone).count == 500)
        #expect(try await newDevice().store.catalog().all.isEmpty)
    }

    @Test func deletionContinuesAfterRestart() async throws {
        let folder = try await sharedLargeFolder(files: 500)
        try await mac.store.moveToTrash(folder.id)
        try await mac.store.deletePermanently(folder.id)
        while let expected = try await mac.store.nextDeletion(limit: 200) {
            let reopened = try Device(vault, root: mac.root)
            let request = try await cloud.sendDeletion(reopened)
            #expect(request?.records.map(\.name) == expected.records.map(\.name))
            #expect(request?.isAtomic == expected.isAtomic)
            await reopened.store.close()
        }
        #expect(try await newDevice().store.catalog().all.isEmpty)
    }

    // MARK: Expiration

    @Test func expirationWaitsForServer() async throws {
        let file = try await sharedFile()
        try await mac.store.moveToTrash(file.id)
        mac.clock.advance(by: 30 * Self.day)
        // The move to the trash was not sent yet.
        #expect(try await mac.store.expireTrash().isEmpty)
        try await cloud.sync(mac)
        #expect(try await mac.store.removeExpiredTrash() == 0)
        #expect(try await mac.store.expireTrash().deleted.count == 1)
        #expect(try await mac.store.trash().isEmpty)
        #expect(try vaultNames(mac) == [file.id.hex])
        _ = try await cloud.sendDeletion(mac)
        #expect(try vaultNames(mac).isEmpty)
        #expect(try mac.rows("SELECT 1 FROM contents").isEmpty)
    }

    /// Nothing confirms the deletion any more, so the hidden content must not stay on the device for good.
    @Test func expirationIsFinishedAfterLeavingCloud() async throws {
        let file = try await sharedFile()
        let other = try await sharedFile("b.pdf")
        try await mac.store.moveToTrash(file.id)
        try await cloud.sync(mac)
        mac.clock.advance(by: 30 * Self.day)
        #expect(try await mac.store.expireTrash().deleted == [file.id])
        try await mac.sync.leaveCloud(for: nil)
        #expect(try await mac.store.removeExpiredTrash() == 0)
        #expect(try vaultNames(mac) == [other.id.hex])
        #expect(try mac.rows("SELECT 1 FROM contents").count == 1)
        #expect(try await mac.store.status(of: other.id).state == .onlyOnThisDevice)
    }

    @Test func restoreElsewhereCancelsExpiration() async throws {
        let folder = try await sharedFolder("F")
        let file = try await sharedFile(in: folder.id)
        try await mac.store.moveToTrash(folder.id)
        try await syncBoth()
        // Before the expiration, but it arrives after it.
        _ = try await phone.store.restore(folder.id)
        mac.clock.advance(by: 30 * Self.day)
        #expect(try await mac.store.expireTrash().deleted.count == 2)
        try await cloud.sync(phone)
        try await cloud.sync(mac)
        #expect(try await mac.store.nextDeletion(limit: 200) == nil)
        #expect(try await mac.store.children(of: folder.id).map(\.id) == [file.id])
        #expect(try await mac.store.status(of: file.id).state == .onDevice)
    }

    @Test func itemChangedAfterFolderWasTrashedIsKept() async throws {
        let folder = try await sharedFolder("F")
        let file = try await sharedFile(in: folder.id)
        let old = try await sharedFile("old.pdf", in: folder.id)
        try await mac.store.moveToTrash(folder.id)
        mac.clock.advance(by: 5 * Self.day)
        _ = try await mac.store.rename(file.id, to: "changed.pdf")
        try await syncBoth()
        mac.clock.advance(by: 25 * Self.day)
        #expect(try await mac.store.expireTrash().deleted.count == 2)
        _ = try await cloud.sendDeletion(mac)
        try await syncBoth()
        for device in [mac, phone] {
            #expect(try await device.store.children(of: nil).map(\.name) == ["changed.pdf"])
            await #expect(throws: StorageError.itemNotFound) { try await device.store.item(old.id) }
        }
    }

    @Test func abandonedChunksAreRemovedAfterSevenDays() async throws {
        let file = try await sharedFile()
        try await delete(file.id, on: mac)
        try await cloud.sync(phone)
        phone.clock.advance(by: 7 * Self.day - 1)
        _ = try await phone.store.expireTrash()
        #expect(try await removals(phone).isEmpty)
        phone.clock.advance(by: 1)
        _ = try await phone.store.expireTrash()
        #expect(try await removals(phone) == [file.id: 3])
        try await phone.store.confirmContentRemoval(of: [file.id])
        _ = try await phone.store.expireTrash()
        #expect(try await removals(phone).isEmpty)
    }

    // MARK: Cancelled deletion

    @Test(arguments: [true, false]) func newerRestoreCancelsUnsentDeletion(_ isComplete: Bool) async throws {
        let folder = try await sharedFolder("F")
        let file = try await sharedFile(in: folder.id, isComplete: isComplete)
        try await mac.store.moveToTrash(folder.id)
        try await syncBoth()
        try await mac.store.deletePermanently(folder.id)
        phone.clock.advance(by: 10)
        _ = try await phone.store.restore(folder.id)
        try await cloud.sync(phone)
        try await cloud.sync(mac)
        #expect(try await mac.store.item(folder.id).trashedAt == nil)
        if isComplete {
            #expect(try await mac.store.status(of: file.id).state == .inCloudOnly)
            #expect(try await mac.store.nextDeletion(limit: 200) == nil)
        } else {
            await #expect(throws: StorageError.itemNotFound) { try await mac.store.item(file.id) }
            #expect(try await cloud.sendDeletion(mac)?.records.count == 1)
        }
    }

    /// Also when the item could have expired already.
    @Test(arguments: [1, 31]) func olderRestoreDoesNotCancelDeletion(days: Double) async throws {
        let folder = try await sharedFolder("F")
        try await mac.store.moveToTrash(folder.id)
        try await syncBoth()
        _ = try await phone.store.restore(folder.id)
        mac.clock.advance(by: days * Self.day)
        try await mac.store.deletePermanently(folder.id)
        try await cloud.sync(phone)
        try await cloud.sync(mac)
        _ = try await cloud.sendDeletion(mac)
        try await cloud.sync(phone)
        #expect(try await phone.store.children(of: nil).isEmpty)
    }

    /// The response to the restore was lost, and then the clock went back.
    @Test func ownRestoreDoesNotCancelDeletion() async throws {
        let folder = try await sharedFolder("F")
        try await mac.store.moveToTrash(folder.id)
        try await syncBoth()
        _ = try await mac.store.restore(folder.id)
        try await cloud.send(mac, losesResponse: true)
        mac.clock.advance(by: -10)
        try await mac.store.moveToTrash(folder.id)
        try await mac.store.deletePermanently(folder.id)
        try await cloud.sync(mac)
        #expect(try await mac.store.children(of: nil).isEmpty)
        #expect(try await cloud.sendDeletion(mac)?.records.count == 1)
    }

    // MARK: Privacy

    @Test func databaseDoesNotRelateRecords() async throws {
        var groups: [Set<SQLValue>] = []
        var folders: [FileID] = []
        for name in ["F", "G", "H"] {
            let folder = try await sharedFolder(name)
            var names: Set<SQLValue> = [.text(try await mac.store.recordName(of: folder.id))]
            for number in 0..<3 {
                let file = try await sharedFile("\(number).pdf", in: folder.id)
                names.insert(.text(try await mac.store.recordName(of: file.id)))
            }
            groups.append(names)
            folders.append(folder.id)
        }
        for id in folders.prefix(2) {
            try await mac.store.moveToTrash(id)
            mac.clock.advance(by: 1)
            try await mac.store.deletePermanently(id)
        }
        let queued = try mac.rows("SELECT key FROM outbox WHERE operation = 'delete'").map(\.[0])
        #expect(Set(queued) == groups[0].union(groups[1]))

        let columns = try mac.rows("SELECT * FROM entries JOIN outbox ON key = record_name")
        for column in columns[0].indices {
            for (value, rows) in Dictionary(grouping: columns, by: { $0[column] }) where value != .null {
                #expect(!groups.contains(Set(rows.map(\.[0]))), "column \(column)")
            }
        }
        let records = Set(try mac.rows("SELECT record_name FROM entries").map(\.[0]))
        for table in ["entries", "outbox", "contents", "chunks", "thumbnails", "modes", "downloads", "inbox"] {
            for row in try mac.rows("SELECT * FROM \(table)") where !records.isDisjoint(with: row) {
                let texts = row.filter { if case .text(let text) = $0 { FileID(hex: text) != nil } else { false } }
                #expect(texts.isEmpty, "\(table)")
            }
        }
    }
}

// MARK: - Helpers

extension TombstoneTests {
    private func syncBoth() async throws {
        for device in [mac, phone, mac] { try await cloud.sync(device) }
    }

    private func sharedFolder(_ name: String) async throws -> CatalogEntry {
        let folder = try await mac.store.createFolder(named: name, in: nil)
        try await syncBoth()
        return folder
    }

    /// 3 chunks, made on the Mac and known to both devices.
    private func sharedFile(
        _ name: String = "a.pdf", in folder: FileID? = nil, isComplete: Bool = true
    ) async throws -> CatalogEntry {
        let file = try await mac.store.importFile(at: vault.makeSource(name, length: 3000), into: folder)
        if isComplete {
            try await cloud.upload(file.id, by: mac)
        } else {
            try await cloud.send(mac, content: 0)
        }
        try await cloud.sync(phone)
        return file
    }

    /// A folder with a folder; the files, without local content, are divided between them.
    private func sharedLargeFolder(files: Int) async throws -> CatalogEntry {
        let folder = try await mac.store.createFolder(named: "F", in: nil)
        let inner = try await mac.store.createFolder(named: "G", in: folder.id)
        let time = mac.clock.now
        let entries = (0..<files).map { number in
            StoredEntry(
                recordName: VaultStore.newRecordName(),
                entry: CatalogEntry(
                    id: FileID(), parentID: number.isMultiple(of: 2) ? folder.id : inner.id, name: "\(number).jpg",
                    kind: .photo, layout: ChunkLayout(chunkSize: 1024, plaintextLength: 2000), createdAt: time,
                    modifiedAt: time))
        }
        try await mac.store.save(entries) { _ in }
        try await cloud.sendAll(mac)
        try await cloud.sync(phone)
        return folder
    }

    /// What a device that knew nothing before sees in iCloud.
    private func newDevice() async throws -> Device {
        let root = vault.root.deletingLastPathComponent().appending(path: UUID().uuidString)
        let device = try Device(vault, root: root)
        try await cloud.fetch(device)
        _ = try await device.store.applyInbox()
        return device
    }

    private func delete(_ id: FileID, on device: Device) async throws {
        try await device.store.moveToTrash(id)
        try await device.store.deletePermanently(id)
        #expect(try await cloud.sendDeletion(device) != nil)
    }

    private func download(_ file: CatalogEntry, to device: Device) async throws {
        #expect(try await device.store.requestDownload(of: file.id, priority: .opened))
        for index in 0..<3 {
            let chunk = try vault.makeDownload(Data(contentsOf: vault.chunkURL(file, index)))
            try await device.sync.storeDownloaded(chunk, index: index, of: file.id)
        }
    }

    private func removals(_ device: Device) async throws -> [FileID: Int] {
        Dictionary(uniqueKeysWithValues: try await device.sync.contentToRemove().map { ($0.id, $0.chunkCount) })
    }

    private func vaultNames(_ device: Device) throws -> [String] {
        let chunks = device.root.appending(path: "chunks")
        return FileManager.default.fileExists(atPath: chunks.path) ? try PosixFileSystem().names(in: chunks) : []
    }
}
