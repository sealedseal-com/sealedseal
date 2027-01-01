import CoreGraphics
import Foundation
import SealedSealCore
import SealedSealFakeCloud
import Synchronization
import Testing

@testable import SealedSealStorage
@testable import SealedSealSync

/// A thumbnail chosen by the user on one of the devices that already have another one.
@Suite(.timeLimit(.minutes(5))) struct ChosenThumbnailTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    private struct Devices {
        let mac, phone: Device
        let video: FileID
    }

    /// Both devices have the video with the thumbnail from the import.
    private func makeDevices() async throws -> Devices {
        let mac = try await Device("Mac", vaults, cloud)
        let phone = try await Device("Phone", vaults, cloud)
        let video = try await mac.importFile("a.mov", chunks: 1, vaults)
        await mac.sync()
        await phone.sync()
        #expect(try await phone.vault.thumbnail(of: video.id) == Data("thumbnail".utf8))
        return Devices(mac: mac, phone: phone, video: video.id)
    }

    /// Returns the new thumbnail. Each shade gives another one.
    private func choose(_ shade: CGFloat, of id: FileID, on device: Device) async throws -> Data {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil, width: 64, height: 36, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: shade, green: shade, blue: shade, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
        try await device.vault.setThumbnail(try #require(context.makeImage()), of: id)
        return try #require(try await device.vault.thumbnail(of: id))
    }

    /// The devices and iCloud have this thumbnail, and nobody sends anything more.
    private func expect(
        _ thumbnail: Data, of id: FileID, on devices: [Device], at location: SourceLocation = #_sourceLocation
    ) async throws {
        let cipher = ThumbnailCipher(vaultKey: vaults.key)
        for _ in 0..<2 { for device in devices { await device.sync() } }
        let saves = await cloud.saves(in: .thumbnails).count
        for device in devices {
            await device.sync()
            #expect(try await device.vault.thumbnail(of: id) == thumbnail, "\(device.name)", sourceLocation: location)
            #expect(try await device.isSettled, "\(device.name)", sourceLocation: location)
        }
        let record = try #require(await cloud.records(in: .thumbnails)[id.hex], sourceLocation: location)
        #expect(try cipher.open(record.sealed, for: id) == thumbnail, sourceLocation: location)
        #expect(await cloud.saves(in: .thumbnails).count == saves, sourceLocation: location)
    }

    @Test func choiceReachesDeviceWithTheOldOne() async throws {
        let devices = try await makeDevices()
        let (mac, phone) = (devices.mac, devices.phone)
        let video = devices.video
        let chosen = try await choose(0.2, of: video, on: mac)
        try await expect(chosen, of: video, on: [mac, phone])
        #expect(try await mac.state.replacedThumbnailVersion == 0)
        #expect(try await phone.state.replacedThumbnailVersion == 1)
        // And back.
        try await expect(try await choose(0.4, of: video, on: phone), of: video, on: [phone, mac])
        #expect(try await mac.state.replacedThumbnailVersion == 1)
    }

    @Test func lastSaveOfTwoChoicesWins() async throws {
        let devices = try await makeDevices()
        let (mac, phone) = (devices.mac, devices.phone)
        let video = devices.video
        _ = try await choose(0.2, of: video, on: mac)
        let last = try await choose(0.4, of: video, on: phone)
        await mac.sync()
        try await expect(last, of: video, on: [phone, mac])
    }

    /// The other device saves its choice after this one has fetched and before it saves.
    @Test func choiceSavedBetweenFetchAndSaveIsReplaced() async throws {
        let devices = try await makeDevices()
        let (mac, phone) = (devices.mac, devices.phone)
        let video = devices.video
        _ = try await choose(0.2, of: video, on: phone)
        let last = try await choose(0.4, of: video, on: mac)
        let isFirst = Mutex(true)
        await cloud.setBeforeCall { call in
            guard call.operation == .save, call.zone == .thumbnails,
                isFirst.withLock({ isFirst in
                    defer { isFirst = false }
                    return isFirst
                })
            else { return }
            await phone.sync()
        }
        await mac.sync()
        #expect(isFirst.withLock { !$0 })
        try await expect(last, of: video, on: [mac, phone])
    }

    /// iCloud stored the choice, but the app ended before the answer.
    @Test(arguments: [false, true]) func lostAnswerDoesNotBringAnOlderChoiceBack(isReplaced: Bool) async throws {
        let devices = try await makeDevices()
        let (mac, phone) = (devices.mac, devices.phone)
        let video = devices.video
        await mac.close()
        let ending = try await Device("Mac", vaults, cloud, failsOnce: true)
        var expected = try await choose(0.2, of: video, on: ending)
        // The first request only learns what iCloud has.
        let before = await cloud.saves(in: .thumbnails).count
        await cloud.setBeforeCall { [cloud] call in
            guard call.operation == .save, call.zone == .thumbnails,
                await cloud.saves(in: .thumbnails).count == before + 2
            else { return }
            await cloud.fail(.afterStoring(.offline), at: call.number)
        }
        await ending.sync()
        await ending.die()
        await cloud.setBeforeCall(nil)
        #expect(try vaultsQuery("SELECT choice FROM outbox WHERE kind = 'thumbnail'") == [[.int(2)]])

        if isReplaced {
            await phone.sync()
            #expect(try await phone.vault.thumbnail(of: video) == expected)
            expected = try await choose(0.4, of: video, on: phone)
            await phone.sync()
        }
        let reopened = try await Device("Mac", vaults, cloud)
        try await expect(expected, of: video, on: [reopened, phone])
    }

    /// Runs `action` once, right before the save of thumbnails with this number, counted from now.
    private func beforeSave(_ number: Int, _ action: @escaping @Sendable (FakeCloud.Call) async -> Void) async {
        let left = Mutex(number)
        await cloud.setBeforeCall { call in
            guard call.operation == .save, call.zone == .thumbnails else { return }
            let isNow = left.withLock { left in
                left -= 1
                return left == 0
            }
            if isNow { await action(call) }
        }
    }

    /// iCloud stored the choice, the answer was lost, and the same request is repeated by itself.
    @Test func repeatedRequestDoesNotReplaceALaterChoice() async throws {
        let devices = try await makeDevices()
        let (mac, phone, video) = (devices.mac, devices.phone, devices.video)
        let first = try await choose(0.2, of: video, on: mac)
        let later = Mutex<Data?>(nil)
        // The first save only learns what iCloud has.
        await beforeSave(2) { [cloud] call in
            await cloud.fail(.afterStoring(.offline), at: call.number)
            await beforeSave(1) { _ in
                await phone.sync()
                #expect((try? await phone.vault.thumbnail(of: video)) == first)
                let chosen = try? await choose(0.4, of: video, on: phone)
                later.withLock { $0 = chosen }
                await phone.sync()
            }
        }
        await mac.sync()
        try await expect(try #require(later.withLock { $0 }), of: video, on: [mac, phone])
    }

    /// iCloud certainly stored nothing of the first request, so the choice stays one.
    @Test(arguments: [CloudError.tooLarge, .storageFull, .throttled(after: nil)])
    func refusedRequestKeepsTheChoice(error: CloudError) async throws {
        let devices = try await makeDevices()
        let (mac, phone, video) = (devices.mac, devices.phone, devices.video)
        let other = try await mac.importFile("b.mov", chunks: 1, vaults)
        await mac.sync()
        _ = try await choose(0.2, of: video, on: phone)
        let last = try await choose(0.4, of: video, on: mac)
        _ = try await choose(0.6, of: other.id, on: mac)
        await beforeSave(1) { [cloud] call in
            await cloud.fail(.before(error), at: call.number)
            await phone.sync()
        }
        await mac.sync()
        try await expect(last, of: video, on: [mac, phone])
    }

    /// The device that chose had no thumbnail before, so nothing was replaced.
    @Test func firstThumbnailOfDeletedFileLeavesNothing() async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let phone = try await Device("Phone", vaults, cloud)
        await cloud.setFailure(.other(code: 1)) { $0.operation == .save && $0.zone == .thumbnails }
        let video = try await phone.importFile("a.mov", chunks: 1, vaults)
        await phone.sync()
        await mac.sync()
        #expect(try await mac.vault.thumbnail(of: video.id) == nil)
        _ = try await choose(0.2, of: video.id, on: mac)
        await mac.engine.attach(nil)
        try await phone.vault.moveToTrash(video.id)
        try await phone.vault.deletePermanently(video.id)
        await phone.sync()
        await cloud.setFailure(.offline) { _ in false }
        await mac.sync()
        #expect(await cloud.records(in: .thumbnails).count == 1)
        await mac.engine.attach(mac.vault)
        await mac.sync()
        #expect(await cloud.records(in: .thumbnails).isEmpty)
    }

    private func vaultsQuery(_ sql: String) throws -> [[SQLValue]] {
        let url = vaults.directory.appending(path: "Mac/catalog.sqlite")
        let database = try Database(url: url, create: false)
        defer { database.close() }
        return try database.rows(sql)
    }

    @Test func choiceWaitsForConnectionAndRestart() async throws {
        let devices = try await makeDevices()
        let (mac, phone) = (devices.mac, devices.phone)
        let video = devices.video
        let chosen = try await choose(0.2, of: video, on: mac)
        await mac.close()
        let reopened = try await Device("Mac", vaults, cloud)
        #expect(try await reopened.vault.thumbnail(of: video) == chosen)
        // Sent also without the key.
        await reopened.engine.attach(nil)
        await reopened.sync()
        await reopened.engine.attach(reopened.vault)
        try await expect(chosen, of: video, on: [phone, reopened])
    }

    /// The thumbnail of the import has not been sent when one of the devices chooses another.
    @Test(arguments: [false, true]) func unsentOriginalGivesWay(isChosenElsewhere: Bool) async throws {
        let mac = try await Device("Mac", vaults, cloud)
        let phone = try await Device("Phone", vaults, cloud)
        await cloud.setFailure(.other(code: 1)) { $0.operation == .save && $0.zone == .thumbnails }
        let video = try await mac.importFile("a.mov", chunks: 1, vaults)
        await mac.sync()
        await phone.sync()
        #expect(await cloud.records(in: .thumbnails).isEmpty)
        #expect(try await phone.vault.thumbnail(of: video.id) == nil)
        await cloud.setFailure(.offline) { _ in false }

        let device = isChosenElsewhere ? phone : mac
        let chosen = try await choose(0.2, of: video.id, on: device)
        await device.sync()
        try await expect(chosen, of: video.id, on: [mac, phone])
    }

    /// The locked device does not know about the deletion and sends its choice after it.
    @Test func choiceForDeletedFileLeavesNothing() async throws {
        let devices = try await makeDevices()
        let (mac, phone) = (devices.mac, devices.phone)
        let video = devices.video
        _ = try await choose(0.2, of: video, on: mac)
        await mac.engine.attach(nil)
        try await phone.vault.moveToTrash(video)
        await #expect(throws: StorageError.itemNotFound) { _ = try await choose(0.3, of: video, on: phone) }
        try await phone.vault.deletePermanently(video)
        await phone.sync()
        #expect(await cloud.records(in: .thumbnails).isEmpty)
        await mac.sync()
        #expect(await cloud.records(in: .thumbnails).count == 1)

        await mac.engine.attach(mac.vault)
        await mac.sync()
        #expect(await cloud.records(in: .thumbnails).isEmpty)
        #expect(try vaultsQuery("SELECT 1 FROM outbox WHERE kind = 'thumbnail'").isEmpty)
        #expect(try vaultsQuery("SELECT 1 FROM old_thumbnails").isEmpty)
    }

    /// One device has not seen the choice when the zone disappears, and both send what they have.
    @Test(arguments: [false, true]) func lostZoneKeepsTheChoice(oldIsFirst: Bool) async throws {
        let devices = try await makeDevices()
        let (mac, phone) = (devices.mac, devices.phone)
        let video = devices.video
        let chosen = try await choose(0.2, of: video, on: mac)
        await mac.sync()
        await cloud.removeZone(.thumbnails)
        let order = oldIsFirst ? [phone, mac] : [mac, phone]
        await order[0].sync()
        try await order[0].engine.uploadAgain()
        await order[0].sync()
        #expect(await cloud.records(in: .thumbnails).count == 1)
        try await expect(chosen, of: video, on: order)
    }

    /// Version 7 saves without looking, which can happen only right after the loss of the zone.
    @Test func overwritingByVersionSevenEndsTheSameEverywhere() async throws {
        let devices = try await makeDevices()
        let (mac, phone) = (devices.mac, devices.phone)
        let video = devices.video
        let old = try #require(await cloud.records(in: .thumbnails)[video.hex])
        _ = try await choose(0.2, of: video, on: mac)
        await mac.sync()
        await phone.sync()
        let record = CloudRecord(name: old.name, sealed: old.sealed)
        for result in try await cloud.device().save([record], in: .thumbnails, policy: .allKeys).values {
            _ = try result.get()
        }
        try await expect(Data("thumbnail".utf8), of: video, on: [mac, phone])
    }
}
