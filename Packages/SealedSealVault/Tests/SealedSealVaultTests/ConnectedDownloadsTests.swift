import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealUI
import Testing

@testable import SealedSealSync
@testable import SealedSealVault

/// Content between two devices through the whole service, with chunks of real size.
@Suite(.timeLimit(.minutes(5)), .watchdog) struct ConnectedDownloadsTests {
    /// Three chunks.
    private static let content = Data((0..<9 << 20).map { UInt8(truncatingIfNeeded: $0 / 7) })

    private let password = "correct horse battery"
    private let cloud = FakeCloud()

    private func importFile(named name: String, on device: TestDevice) async throws -> FileID {
        let source = device.place.directory.appending(path: name)
        try Self.content.write(to: source)
        let id = try await device.service.importFile(at: source, into: nil) { _ in }.id
        await device.sync()
        return id
    }

    private func loadCount() async -> Int { await cloud.calls.filter { $0.operation == .loadChunk }.count }

    private func read(_ id: FileID, _ range: Range<Int>, on device: TestDevice) async throws -> Data {
        try await device.service.openContent(id).read(Int64(range.lowerBound)..<Int64(range.upperBound))
    }

    /// Nothing else starts a cycle here.
    @Test func keepingEverythingStartsDownloads() async throws {
        let mac = await TestDevice(cloud)
        _ = try await mac.service.createVault(password: password)
        try await mac.service.startSync()
        let video = try await importFile(named: "video.mov", on: mac)

        let defaults = MemoryDefaults()
        defaults.set(false, forKey: StoredVaultService.keepsEverythingKey)
        let other = await TestDevice(cloud, defaults: defaults)
        try await other.service.joinVault(password: password)
        await other.sync()
        #expect(await loadCount() == 0)

        try await other.service.setKeepsEverythingOnDevice(true)
        // A change waits 2 seconds, the regular cycle 15 minutes.
        for _ in 0..<3000 {
            if try await other.service.status(of: video).state == .onDevice { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await other.service.status(of: video).state == .onDevice)
    }

    @Test func fileImportedOnOneDeviceOpensOnOther() async throws {
        let content = Self.content
        let mac = await TestDevice(cloud)
        _ = try await mac.service.createVault(password: password)
        try await mac.service.startSync()
        let video = try await importFile(named: "video.mov", on: mac)
        let other = try await importFile(named: "other.mov", on: mac)

        var phone = await TestDevice(cloud, isMac: false)
        try await phone.service.joinVault(password: password)
        await phone.sync()
        #expect(try await phone.names().sorted() == ["other.mov", "video.mov"])
        #expect(await loadCount() == 0)
        #expect(try await read(video, 0..<10, on: phone) == content[0..<10])
        #expect(await loadCount() == 1)
        // The interface learns that the file is partly here now.
        await phone.waitForState { $0.contentVersion == 1 }

        await phone.restart()
        try await phone.service.unlock(password: password)
        #expect(try await read(video, 0..<content.count, on: phone) == content)
        #expect(await loadCount() == 3)

        // What is here stays readable, the rest says why it is not.
        phone.cloud.setOffline(true)
        await phone.restart()
        try await phone.service.unlock(password: password)
        #expect(try await read(video, 0..<content.count, on: phone) == content)
        await #expect(throws: VaultError.notAvailableOffline) { try await read(other, 0..<10, on: phone) }
        let target = phone.place.directory.appending(path: "export.mov")
        await #expect(throws: VaultError.notAvailableOffline) { try await phone.service.export(other, to: target) }
        #expect(!FileManager.default.fileExists(atPath: target.path))

        phone.cloud.setOffline(false)
        try await phone.service.export(other, to: target)
        #expect(try Data(contentsOf: target) == content)
    }

    /// The percentage follows the chunks a viewer loads and the cleaning of the cache, and the interface learns of both.
    @Test func partOnDeviceFollowsReaderAndCache() async throws {
        let mac = await TestDevice(cloud)
        _ = try await mac.service.createVault(password: password)
        try await mac.service.startSync()
        let video = try await importFile(named: "video.mov", on: mac)
        let phone = await TestDevice(cloud, isMac: false)
        try await phone.service.joinVault(password: password)
        await phone.sync()

        // The chunks have 4, 4 and 1 MB.
        for (version, offset, percent) in [(1, 8 << 20, 11), (2, 0, 55)] {
            _ = try await read(video, offset..<offset + 10, on: phone)
            await phone.waitForState { $0.contentVersion == version }
            #expect(try await phone.service.status(of: video).state == .partial(percent: percent))
        }

        try await phone.service.openStore().setConfiguration(.init(cacheLimitBytes: 0, keepEverythingLocal: false))
        await phone.waitForState { $0.cacheVersion == 1 }
        #expect(try await phone.service.status(of: video).state == .inCloudOnly)
    }

    /// The interface tells what can be seen just after the unlock, when the engine may not have the vault yet.
    @Test func uploadOfOtherDeviceReachesInterface() async throws {
        let mac = await TestDevice(cloud)
        _ = try await mac.service.createVault(password: password)
        try await mac.service.startSync()
        await mac.sync()
        await cloud.setBeforeCall { call in
            while call.operation == .saveChunk, !call.names[0].hasSuffix("-0"), !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let source = mac.place.directory.appending(path: "video.mov")
        try Self.content.write(to: source)
        let video = try await mac.service.importFile(at: source, into: nil) { _ in }.id
        await mac.service.engine?.syncNow()
        while await cloud.names(in: .chunks).isEmpty { try await Task.sleep(for: .milliseconds(5)) }

        var phone = await TestDevice(cloud, isMac: false)
        try await phone.service.joinVault(password: password)
        await phone.sync()
        #expect(try await phone.service.status(of: video).state == .notUploadedYet)
        await phone.restart()
        try await phone.service.unlock(password: password)
        await phone.service.setShownItems([video])
        // 4 of 9 MB.
        await phone.waitForState { $0.uploadsElsewhere[video] != nil }
        #expect(try await phone.service.status(of: video).state == .uploadingElsewhere(percent: 44))
        #expect(await loadCount() == 0)
        await phone.service.lock()
        await phone.waitForState { $0.uploadsElsewhere.isEmpty }
        for device in [mac, phone] { await device.service.engine?.stop() }
    }

    /// The report of issue #196: turning the switch off removed the video from the Mac at once.
    @Test func videoNoLongerKeptStaysOnDevice() async throws {
        let defaults = MemoryDefaults()
        defaults.set(false, forKey: StoredVaultService.keepsEverythingKey)
        let mac = await TestDevice(cloud, defaults: defaults)
        _ = try await mac.service.createVault(password: password)
        try await mac.service.startSync()
        let video = try await importFile(named: "video.mov", on: mac)
        try await mac.service.setMode(.alwaysOffline, of: video)
        #expect(try await mac.service.status(of: video) == .init(state: .onDevice, mode: .alwaysOffline, source: .own))

        try await mac.service.setMode(.automatic, of: video)
        #expect(try await mac.service.status(of: video) == .init(state: .onDevice))
        #expect(try await read(video, 0..<Self.content.count, on: mac) == Self.content)
        #expect(await loadCount() == 0)
        // The other action of the menu still removes it.
        #expect(try await mac.service.removeFromDevice(video) == 0)
        #expect(try await mac.service.status(of: video) == .init(state: .inCloudOnly))
    }

    /// The total follows a file that is read and then removed by the user, also from the viewer, which loads no list.
    @Test func totalFollowsReaderAndRelease() async throws {
        let mac = await TestDevice(cloud)
        _ = try await mac.service.createVault(password: password)
        try await mac.service.startSync()
        let video = try await importFile(named: "video.mov", on: mac)
        let phone = await TestDevice(cloud, isMac: false)
        try await phone.service.joinVault(password: password)
        await phone.sync()

        let size = Int64(Self.content.count)
        #expect(try await phone.service.usage() == StorageUsage(vaultBytes: size, localBytes: 0))
        _ = try await read(video, 0..<10, on: phone)
        await phone.waitForState { $0.contentVersion == 1 }
        #expect(try await phone.service.usage() == StorageUsage(vaultBytes: size, localBytes: 4 << 20))
        #expect(try await phone.service.removeFromDevice(video) == 0)
        await phone.waitForState { $0.cacheVersion == 1 }
        #expect(try await phone.service.usage() == StorageUsage(vaultBytes: size, localBytes: 0))

        // An always online file leaves by itself, when the mode is chosen and when its reader is gone.
        _ = try await read(video, 0..<10, on: phone)
        #expect(try await phone.service.usage().localBytes > 0)
        try await phone.service.setMode(.alwaysOnline, of: video)
        await phone.waitForState { $0.cacheVersion == 2 }
        _ = try await read(video, 0..<10, on: phone)
        await phone.waitForState { $0.cacheVersion == 3 }
        #expect(try await phone.service.usage() == StorageUsage(vaultBytes: size, localBytes: 0))
    }

    /// A Mac keeps everything, a phone only what was opened there.
    @Test(arguments: [true, false]) func joinedDeviceKeepsWhatItShould(isMac: Bool) async throws {
        let first = await TestDevice(cloud)
        _ = try await first.service.createVault(password: password)
        try await first.service.startSync()
        _ = try await importFile(named: "video.mov", on: first)

        let joined = await TestDevice(cloud, isMac: isMac)
        try await joined.service.joinVault(password: password)
        await joined.sync()
        #expect(await loadCount() == (isMac ? 3 : 0))
    }

    /// The vault was opened as one that is only on this device, where everything must stay.
    @Test(arguments: [true, false]) func turningSyncOnAppliesToOpenVault(isMac: Bool) async throws {
        let first = await TestDevice(cloud, isMac: isMac)
        _ = try await first.service.createVault(password: password)
        try await first.service.startSync()
        await first.sync()

        let other = await TestDevice(cloud)
        try await other.service.joinVault(password: password)
        _ = try await importFile(named: "video.mov", on: other)
        await first.sync()
        #expect(try await first.names() == ["video.mov"])
        #expect(await loadCount() == (isMac ? 3 : 0))
    }
}
