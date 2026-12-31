import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import SealedSealUI
import Synchronization
import Testing

@testable import SealedSealSync
@testable import SealedSealVault

/// A Mac and a phone with one vault, through the whole service and the real encryption, with files of real sizes.
///
/// Months offline and thousands of random steps are in `LongRunTests` of `SealedSealSync`.
@Suite(.timeLimit(.minutes(5)), .watchdog) struct TwoDevicesTests {
    private let password = "correct horse battery"
    private let newPassword = "another long password"
    private let cloud = FakeCloud()

    // MARK: The goal of the phase

    /// Two devices agree on the content even after failures of the network and after the storage was full.
    @Test func phaseThreeIsDone() async throws {
        let mac = try await makeMac()
        await cloud.setQuota(150 << 20)
        var random = SeededGenerator(state: 14)
        let first = await cloud.calls.count
        for call in 1...600 where Int.random(in: 0..<20, using: &random) == 0 {
            let failures: [FakeCloud.Failure] = [
                .before(.offline), .afterStoring(.offline), .before(.throttled(after: 0.1)),
                .afterStoring(.other(code: 1)),
            ]
            await cloud.fail(failures.randomElement(using: &random) ?? .before(.offline), at: first + call)
        }
        var folders: [FileID] = []
        var files: [(id: FileID, hash: SHA256Digest)] = []
        for (number, size) in [100, 80, 60, 40, 15, 5].enumerated() {
            if number.isMultiple(of: 2) {
                let folder = try await mac.service.createFolder(named: "Folder \(number)", in: folders.last)
                folders.append(folder.id)
            }
            files.append(try await importFile("\(number).mov", length: size << 20, into: folders.last, on: mac))
        }
        await mac.sync()
        await mac.waitForState { $0.pause == .storageFull }

        let phone = await TestDevice(cloud, isMac: false)
        for _ in 0..<10 where phone.hasNothing { try? await phone.service.joinVault(password: password) }
        await phone.sync()
        await cloud.setQuota(nil)
        for device in [mac, phone] { await device.sync() }

        // Both change the same items before they learn about each other.
        _ = try await mac.service.rename(files[0].id, to: "Renamed on the Mac.mov")
        _ = try await phone.service.move(files[0].id, into: folders[2])
        _ = try await mac.service.move(files[1].id, into: nil)
        _ = try await phone.service.rename(files[1].id, to: "Renamed on the phone.mov")
        try await mac.service.moveToTrash(files[5].id)
        _ = try await phone.service.rename(files[5].id, to: "Renamed in the trash.mov")
        _ = try await mac.service.rename(folders[1], to: "Older name")
        _ = try await phone.service.rename(folders[1], to: "Newer name")
        async let macSync: Void = mac.sync()
        async let phoneSync: Void = phone.sync()
        _ = await (macSync, phoneSync)
        for device in [mac, phone, mac, phone] { await device.sync() }

        let (macTree, phoneTree) = (try await tree(mac), try await tree(phone))
        #expect(macTree == phoneTree)
        #expect(macTree.count == 9)
        for path in [
            "/Folder 0/Newer name/Folder 4/Renamed on the Mac.mov", "/Renamed on the phone.mov",
            "trash Renamed in the trash.mov",
        ] {
            #expect(macTree.contains { $0.hasPrefix(path) }, "\(path)")
        }
        _ = try await phone.service.restore(files[5].id)
        for file in files { #expect(try await hash(of: file.id, on: phone) == file.hash) }
    }

    // MARK: The life of a file

    @Test func fileLivesOnBothDevices() async throws {
        let mac = try await makeMac()
        let photo = try await mac.service.importFile(at: makePhoto(on: mac), into: nil) { _ in }.id
        let video = try await importFile("video.mov", length: 13 << 20, on: mac)
        await mac.sync()

        let phone = try await makePhone()
        let picture = try #require(try await mac.service.thumbnail(of: photo))
        #expect(try await phone.service.thumbnail(of: photo) == picture)
        #expect(await loadCount() == 0)
        // A player needs only the end of the video.
        let reader = try await phone.service.openContent(video.id)
        _ = try await reader.read(reader.length - 100..<reader.length)
        #expect(await loadCount() == 1)
        #expect(try await phone.service.status(of: video.id).state == .partial(percent: 7))

        // Kept on the phone, released there and loaded again.
        try await phone.service.setMode(.alwaysOffline, of: video.id)
        await phone.sync()
        #expect(try await phone.service.status(of: video.id).state == .onDevice)
        try await phone.service.setMode(.automatic, of: video.id)
        #expect(try await phone.service.removeFromDevice(video.id) == 0)
        #expect(try await hash(of: video.id, on: phone) == video.hash)

        // The device that imported the file lets its copy go too, and then iCloud has the only one.
        try await mac.service.setKeepsEverythingOnDevice(false)
        #expect(try await mac.service.removeFromDevice(video.id) == 0)
        #expect(localChunks(of: video.id, on: mac) == 0)
        #expect(try await mac.service.status(of: video.id).state == .inCloudOnly)
        #expect(try await hash(of: video.id, on: mac) == video.hash)
    }

    /// A file without a viewer: an unknown extension, none and an empty one.
    @Test func otherFilesLiveOnBothDevices() async throws {
        let mac = try await makeMac()
        var files: [(id: FileID, hash: SHA256Digest)] = []
        for (name, length) in [("disk.qqq", 9 << 20), ("Makefile", 100), ("empty.zip", 0)] {
            files.append(try await importFile(name, length: length, on: mac))
        }
        await mac.sync()
        let phone = try await makePhone()
        #expect(try await tree(phone) == tree(mac))
        for file in files {
            #expect(try await phone.service.item(file.id).kind == .other)
            #expect(try await phone.service.thumbnail(of: file.id) == nil)
            #expect(try await hash(of: file.id, on: phone) == file.hash)
        }
        try await phone.service.setMode(.alwaysOffline, of: files[0].id)
        try await phone.service.moveToTrash(files[1].id)
        for device in [phone, mac] { await device.sync() }
        #expect(try await phone.service.status(of: files[0].id).state == .onDevice)
        #expect(try await mac.service.trash().map(\.id) == [files[1].id])
    }

    private func makePhoto(on device: TestDevice) throws -> URL {
        let context = try #require(
            CGContext(
                data: nil, width: 1200, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 0.8, green: 0.2, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 900))
        let url = device.place.directory.appending(path: "photo.jpg")
        let target = try #require(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(target, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(target))
        return url
    }

    /// The phone is offline with a copy of the file, or is just downloading it.
    @Test(arguments: [false, true]) func deletedFileDisappearsFromOtherDevice(whileLoading: Bool) async throws {
        let mac = try await makeMac()
        let file = try await importFile("video.mov", length: 13 << 20, on: mac).id
        await mac.sync()
        let phone = try await makePhone()
        let reader = try await phone.service.openContent(file)
        let isDeleted = Mutex(false)
        if whileLoading {
            await cloud.setBeforeCall { call in
                while call.operation == .loadChunk, !isDeleted.withLock({ $0 }), !Task.isCancelled {
                    await Task.yield()
                }
            }
            try await phone.service.setMode(.alwaysOffline, of: file)
            await phone.service.engine?.syncNow()
            while await loadCount() == 0 { await Task.yield() }
        } else {
            try await phone.service.setMode(.alwaysOffline, of: file)
            await phone.sync()
            #expect(localChunks(of: file, on: phone) == 4)
            phone.cloud.setOffline(true)
            _ = try await phone.service.rename(file, to: "changed offline.mov")
        }
        try await mac.service.moveToTrash(file)
        try await mac.service.deletePermanently(file)
        await mac.sync()
        #expect(await chunkCount(of: file) == 0)

        isDeleted.withLock { $0 = true }
        phone.cloud.setOffline(false)
        for device in [phone, mac, phone] { await device.sync() }
        await #expect(throws: VaultError.itemNotFound) { try await phone.service.openContent(file) }
        await #expect(throws: VaultError.self) { try await reader.read(0..<10) }
        for device in [mac, phone] {
            #expect(try await tree(device).isEmpty)
            #expect(localChunks(of: file, on: device) == 0)
        }
        #expect(await chunkCount(of: file) == 0)
    }

    // MARK: Interruptions

    /// The app ends while it waits after each call in turn. The server has done the work, but nobody told the app.
    @Test func killedUploadIsFinished() async throws {
        var mac = try await makeMac()
        var files: [(id: FileID, hash: SHA256Digest)] = []
        for call in 1...16 {
            let file = try await importFile("\(call).mov", length: 9 << 20, on: mac)
            files.append(file)
            let last = await cloud.calls.count + call
            await cloud.fail(.afterStoring(.offline), at: last)
            let isDone = Mutex(false)
            let work = Task { [mac] in
                await mac.sync()
                isDone.withLock { $0 = true }
            }
            while await cloud.calls.count < last, !isDone.withLock({ $0 }) { await Task.yield() }
            // It may be released only when iCloud really has everything.
            let isComplete = await chunkCount(of: file.id) == 3
            if !isComplete {
                await #expect(throws: (any Error).self) { try await mac.service.engine?.vault?.release(file.id) }
            }
            await mac.restart()
            await work.value
            // First as after a notification, without the key.
            if call.isMultiple(of: 2) { await mac.service.synchronize() }
            try await mac.service.unlock(password: password)
            await mac.sync()
            #expect(try await mac.service.status(of: file.id).state == .onDevice, "Call \(call)")
            #expect(await chunkCount(of: file.id) == 3, "Call \(call)")
        }
        let phone = try await makePhone()
        for file in files { #expect(try await hash(of: file.id, on: phone) == file.hash) }
    }

    /// The other account has a vault of its own, and the switch comes in the middle of an upload.
    @Test func uploadIntoOtherAccountDoesNotCount() async throws {
        let stranger = await TestDevice(cloud, account: "other")
        _ = try await stranger.service.createVault(password: newPassword)
        try await stranger.service.startSync()
        await stranger.sync()
        let foreign = await cloud.records(in: .catalog, account: "other")

        let mac = try await makeMac()
        let file = try await importFile("video.mov", length: 33 << 20, on: mac)
        await cloud.setAfterCall { call in if call.operation == .saveChunk { mac.cloud.signIn(to: "other") } }
        await mac.sync()
        await cloud.setAfterCall(nil)
        await mac.sync()
        await mac.waitForState { $0.pause == .otherAccount }
        #expect(await cloud.records(in: .catalog, account: "other") == foreign)
        try await mac.service.setKeepsEverythingOnDevice(false)
        await #expect(throws: VaultError.self) { try await mac.service.removeFromDevice(file.id) }

        mac.cloud.signIn(to: FakeCloud.defaultAccount)
        for _ in 0..<2 { await mac.sync() }
        #expect(await chunkCount(of: file.id) == 9)
        let phone = try await makePhone()
        #expect(try await hash(of: file.id, on: phone) == file.hash)
        #expect(try await mac.service.removeFromDevice(file.id) == 0)
        #expect(try await hash(of: file.id, on: mac) == file.hash)
        await stranger.sync()
        #expect(try await tree(stranger).isEmpty)
    }

    /// Each device has one of the files whole when the vault disappears from iCloud. One uploads it again and in the middle
    /// of it the account changes for a while. In the end iCloud has both files and only then the copies may go.
    @Test func removedVaultIsRestoredByBothDevices() async throws {
        let mac = try await makeMac()
        try await mac.service.setKeepsEverythingOnDevice(false)
        let phone = try await makePhone()
        let macFile = try await importFile("mac.mov", length: 33 << 20, on: mac)
        let phoneFile = try await importFile("phone.mov", length: 13 << 20, on: phone)
        for device in [mac, phone, mac] { await device.sync() }
        try await cloud.device(account: "other").createZones(Set(CloudZone.allCases))
        await cloud.removeAllData()
        for device in [mac, phone] {
            await device.sync()
            await device.waitForState { $0.pause == .removedFromCloud }
        }

        await cloud.setAfterCall { call in if call.operation == .saveChunk { mac.cloud.signIn(to: "other") } }
        try await mac.service.resolveRemovedVault(uploadAgain: true)
        await mac.sync()
        await cloud.setAfterCall(nil)
        await mac.sync()
        await mac.waitForState { $0.pause == .otherAccount }
        await #expect(throws: VaultError.self) { try await mac.service.removeFromDevice(macFile.id) }

        mac.cloud.signIn(to: FakeCloud.defaultAccount)
        for device in [mac, mac, phone, mac, phone] { await device.sync() }
        #expect(await chunkCount(of: macFile.id) == 9)
        #expect(await chunkCount(of: phoneFile.id) == 4)
        for (device, own, foreign) in [(mac, macFile, phoneFile), (phone, phoneFile, macFile)] {
            #expect(try await device.service.itemsWithMissingContent().isEmpty)
            #expect(try await device.service.removeFromDevice(own.id) == 0)
            #expect(localChunks(of: own.id, on: device) == 0)
            #expect(try await hash(of: foreign.id, on: device) == foreign.hash)
        }
        #expect(try await hash(of: macFile.id, on: mac) == macFile.hash)
        #expect(try await hash(of: phoneFile.id, on: phone) == phoneFile.hash)
    }

    // MARK: Keys

    @Test func passwordChangesWhileOtherDeviceIsOffline() async throws {
        let mac = try await makeMac()
        let file = try await importFile("a.mov", length: 100_000, on: mac)
        await mac.sync()
        let phone = try await makePhone()
        phone.cloud.setOffline(true)
        try await mac.service.changePassword(from: password, to: newPassword)
        await phone.service.lock()
        try await phone.service.unlock(password: password)

        phone.cloud.setOffline(false)
        await phone.sync()
        await phone.service.lock()
        try await phone.service.unlock(password: newPassword)
        await phone.service.lock()
        await #expect(throws: VaultError.wrongPassword) { try await phone.service.unlock(password: password) }
        try await phone.service.unlock(password: newPassword)
        #expect(try await hash(of: file.id, on: phone) == file.hash)

        // A damaged header stops only a device that has none.
        let damaged = CloudRecord(name: SyncStore.headerName, sealed: Data("damaged".utf8))
        for result in try await mac.cloud.save([damaged], in: .catalog, policy: .allKeys).values {
            _ = try result.get()
        }
        let third = await TestDevice(cloud)
        await #expect(throws: VaultError.self) { try await third.service.joinVault(password: newPassword) }
        #expect(third.hasNothing)
        await mac.sync()
        try await mac.service.changePassword(from: newPassword, to: password)
        try await third.service.joinVault(password: password)
        await third.sync()
        #expect(try await hash(of: file.id, on: third) == file.hash)
    }

    // MARK: Nothing readable

    @Test func nothingReadableInCloudOrOnDisk() async throws {
        let names = ["Dovolená u moře.jpg", "Nájemní smlouva.txt", "Rodinné dokumenty", "Přejmenováno.txt"]
        let mac = await TestDevice(cloud)
        let recoveryKey = try await mac.service.createVault(password: password)
        try await mac.service.startSync()
        let folder = try await mac.service.createFolder(named: names[2], in: nil)
        let photo = mac.place.directory.appending(path: names[0])
        try FileManager.default.moveItem(at: makePhoto(on: mac), to: photo)
        let marker = Data("READABLE-CONTENT-MARKER".utf8)
        let text = mac.place.directory.appending(path: names[1])
        try Data((0..<400_000).flatMap { _ in marker }).write(to: text)
        var ids: [FileID] = []
        for source in [photo, text] {
            ids.append(try await mac.service.importFile(at: source, into: folder.id) { _ in }.id)
        }
        await mac.sync()
        let phone = try await makePhone()
        _ = try await phone.service.rename(ids[1], to: names[3])
        try await phone.service.setMode(.alwaysOffline, of: folder.id)
        for device in [phone, mac] { await device.sync() }
        try await mac.service.changePassword(from: password, to: newPassword)

        let header = try #require(try VaultStore.storedHeader(at: mac.place.root))
        let key = try header.unlock(password: newPassword, hasher: FastHasher())
        var keys = [key.rawBytes, recoveryKey.rawBytes]
        for derived in [key.catalogKey(), key.thumbnailKey()] + ids.map(key.fileKey) {
            keys.append(derived.withUnsafeBytes { Data($0) })
        }
        var secrets = [marker, try Data(contentsOf: photo).prefix(4000).suffix(64)]
        secrets.append(try #require(try await mac.service.thumbnail(of: ids[0])).suffix(64))
        for word in names + [password, newPassword] {
            for form in [word, word.decomposedStringWithCanonicalMapping] {
                secrets += [String.Encoding.utf8, .utf16LittleEndian, .utf16BigEndian].compactMap {
                    form.data(using: $0)
                }
            }
        }
        for key in keys {
            let hex = key.map { String(format: "%02x", $0) }.joined()
            secrets += [key, Data(key.base64EncodedString().utf8), Data(hex.utf8), Data(hex.uppercased().utf8)]
        }

        var places: [String: Data] = [:]
        for zone in CloudZone.allCases {
            for (name, record) in await cloud.records(in: zone) { places["\(zone) \(name)"] = record.sealed }
        }
        #expect(places.count == 9)
        for device in [mac, phone] {
            for (path, data) in try device.place.contents() { places["\(device.isMac) \(path)"] = data }
        }
        for (place, data) in places {
            for (number, secret) in secrets.enumerated() {
                #expect(data.range(of: secret) == nil, "Secret \(number) in \(place)")
                #expect(Data(place.utf8).range(of: secret) == nil, "Secret \(number) in the name \(place)")
            }
        }
    }

    // MARK: Large catalog

    /// 10,000 files with thumbnails of 20 KB can be browsed after the first page.
    @Test func firstSyncOfLargeCatalog() async throws {
        let mac = try await makeMac()
        let header = try #require(try VaultStore.storedHeader(at: mac.place.root))
        let key = try header.unlock(password: password, hasher: FastHasher())
        let (entries, thumbnails) = (CatalogCipher(vaultKey: key), ThumbnailCipher(vaultKey: key))
        let (count, now) = (10_000, Date())
        for start in stride(from: 0, to: count, by: 50) {
            var records: (catalog: [CloudRecord], thumbnails: [CloudRecord]) = ([], [])
            for number in start..<start + 50 {
                let entry = CatalogEntry(
                    id: FileID(), parentID: nil, name: "\(number).jpg", kind: .photo,
                    layout: ChunkLayout(plaintextLength: 3_000_000), createdAt: now, modifiedAt: now)
                let name = UUID().uuidString.lowercased()
                records.catalog.append(
                    CloudRecord(name: name, sealed: try entries.seal(entry, recordName: name), content: 1))
                let image = Data(repeating: UInt8(truncatingIfNeeded: number), count: 20_000)
                records.thumbnails.append(
                    CloudRecord(name: entry.id.hex, sealed: try thumbnails.seal(image, for: entry.id)))
            }
            for (zone, part) in [(CloudZone.catalog, records.catalog), (.thumbnails, records.thumbnails)] {
                for result in try await mac.cloud.save(part, in: zone, policy: .allKeys).values { _ = try result.get() }
            }
        }

        let phone = await TestDevice(cloud, isMac: false)
        let clock = ContinuousClock()
        let start = clock.now
        let pages = Mutex(0)
        let browsable = Mutex<(items: Int, time: Duration)?>(nil)
        await cloud.setBeforeCall { [service = phone.service] call in
            guard call.operation == .changes, call.zone == .catalog,
                pages.withLock({
                    $0 += 1
                    return $0
                }) == 2
            else { return }
            let items = (try? await service.children(of: nil).count) ?? 0
            browsable.withLock { $0 = (items, clock.now - start) }
        }
        try await phone.service.joinVault(password: password)
        await phone.sync()
        let whole = clock.now - start
        let first = try #require(browsable.withLock { $0 })
        #expect(first.items >= 399)
        #expect(try await phone.names().count == count)
        let last = try #require(try await phone.service.children(of: nil).last)
        #expect(try await phone.service.thumbnail(of: last.id)?.count == 20_000)
        #expect(await loadCount() == 0)
        print("First page of the catalog after \(first.time), the whole one with thumbnails after \(whole)")
    }
}

/// SplitMix64, so that a failure can be repeated with the same seed.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

// MARK: - Helpers

extension TwoDevicesTests {
    private func makeMac() async throws -> TestDevice {
        let mac = await TestDevice(cloud)
        _ = try await mac.service.createVault(password: password)
        try await mac.service.startSync()
        await mac.sync()
        return mac
    }

    private func makePhone() async throws -> TestDevice {
        let phone = await TestDevice(cloud, isMac: false)
        try await phone.service.joinVault(password: password)
        await phone.sync()
        return phone
    }

    private struct Source {
        let url: URL
        let hash: SHA256Digest
    }

    /// Writes made-up content, each megabyte different, and returns its hash.
    private func makeSource(_ name: String, length: Int, on device: TestDevice) throws -> Source {
        let url = device.place.directory.appending(path: name)
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        var (hash, left, number) = (SHA256(), length, UInt64.random(in: 0...(.max >> 1)))
        while left > 0 {
            number += 1
            let line = withUnsafeBytes(of: number) { Data($0) }
            let part = Data(repeating: UInt8(truncatingIfNeeded: number), count: min(left, 1 << 20) - min(left, 8))
            let block = (line + part).prefix(left)
            hash.update(data: block)
            try file.write(contentsOf: block)
            left -= block.count
        }
        return Source(url: url, hash: hash.finalize())
    }

    private func importFile(
        _ name: String, length: Int, into folder: FileID? = nil, on device: TestDevice
    ) async throws -> (id: FileID, hash: SHA256Digest) {
        let source = try makeSource(name, length: length, on: device)
        defer { try? FileManager.default.removeItem(at: source.url) }
        return (try await device.service.importFile(at: source.url, into: folder) { _ in }.id, source.hash)
    }

    private func hash(of id: FileID, on device: TestDevice) async throws -> SHA256Digest {
        let reader = try await device.service.openContent(id)
        var hash = SHA256()
        for start in stride(from: 0, to: reader.length, by: 4 << 20) {
            hash.update(data: try await reader.read(start..<min(start + 4 << 20, reader.length)))
        }
        return hash.finalize()
    }

    /// Everything in the vault, one line for each item.
    private func tree(_ device: TestDevice, in folder: FileID? = nil, path: String = "") async throws -> [String] {
        var lines =
            folder == nil ? try await device.service.trash().map { "trash \($0.name) \($0.id.hex)" }.sorted() : []
        for item in try await device.service.children(of: folder) {
            lines.append("\(path)/\(item.name) \(item.id.hex)")
            if item.kind == .folder { lines += try await tree(device, in: item.id, path: "\(path)/\(item.name)") }
        }
        return folder == nil ? lines.sorted() : lines
    }

    private func localChunks(of id: FileID, on device: TestDevice) -> Int {
        let folder = device.place.root.appending(path: "chunks/\(id.hex)")
        return (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count) ?? 0
    }

    private func loadCount() async -> Int { await cloud.calls.filter { $0.operation == .loadChunk }.count }

    private func chunkCount(of id: FileID) async -> Int {
        await cloud.names(in: .chunks).filter { $0.hasPrefix(id.hex) }.count
    }
}
