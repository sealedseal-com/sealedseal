import CoreGraphics
import Foundation
import SealedSealCore
import SealedSealFakeCloud
import Testing

@testable import SealedSealStorage
@testable import SealedSealSync

/// The picture of a folder on two devices. It travels as a chosen thumbnail, see `ChosenThumbnailTests`.
@Suite(.timeLimit(.minutes(5))) struct FolderPictureTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    private struct Devices {
        let mac, phone: Device
        let folder: FileID
    }

    /// Both have the folder, without a picture.
    private func makeDevices() async throws -> Devices {
        let mac = try await Device("Mac", vaults, cloud)
        let phone = try await Device("Phone", vaults, cloud)
        let folder = try await mac.vault.createFolder(named: "a", in: nil)
        await mac.sync()
        await phone.sync()
        return Devices(mac: mac, phone: phone, folder: folder.id)
    }

    private func image(_ shade: CGFloat) throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil, width: 64, height: 52, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: shade, green: shade, blue: shade, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 52))
        return try #require(context.makeImage())
    }

    /// Each shade gives another picture; `nil` removes it. Returns what the device then has.
    private func choose(_ shade: CGFloat?, of id: FileID, on device: Device) async throws -> Data? {
        try await device.vault.setPicture(try shade.map(image), ofFolder: id)
        return try await device.vault.thumbnail(of: id)
    }

    /// All devices have this picture and nobody sends anything more.
    private func expect(
        _ picture: Data?, of id: FileID, on devices: [Device], at location: SourceLocation = #_sourceLocation
    ) async throws {
        for _ in 0..<2 { for device in devices { await device.sync() } }
        let saves = await cloud.saves(in: .thumbnails).count
        for device in devices {
            await device.sync()
            #expect(try await device.vault.thumbnail(of: id) == picture, "\(device.name)", sourceLocation: location)
            #expect(try await device.isSettled, "\(device.name)", sourceLocation: location)
        }
        let record = try #require(await cloud.records(in: .thumbnails)[id.hex], sourceLocation: location)
        let stored = try ThumbnailCipher(vaultKey: vaults.key).open(record.sealed, for: id)
        #expect(stored == picture ?? Data(), sourceLocation: location)
        #expect(await cloud.saves(in: .thumbnails).count == saves, sourceLocation: location)
    }

    @Test func pictureIsChosenReplacedAndRemovedEverywhere() async throws {
        let devices = try await makeDevices()
        let (mac, phone, folder) = (devices.mac, devices.phone, devices.folder)
        let first = try #require(try await choose(0.2, of: folder, on: mac))
        try await expect(first, of: folder, on: [mac, phone])
        // The rows on the other device ask for it, because something has arrived.
        #expect(try await phone.state.thumbnailVersion > 0)
        let second = try #require(try await choose(0.6, of: folder, on: phone))
        #expect(second != first)
        try await expect(second, of: folder, on: [phone, mac])
        #expect(try await choose(nil, of: folder, on: mac) == nil)
        try await expect(nil, of: folder, on: [mac, phone])
        #expect(try await phone.state.replacedThumbnailVersion == 1)
        try await expect(try await choose(0.2, of: folder, on: phone), of: folder, on: [phone, mac])
    }

    /// Both change it before they hear of each other. The last save wins, whether it is a picture or its removal.
    @Test(arguments: [(nil, 0.6), (0.6, nil), (0.6, 0.8), (nil, nil)] as [(CGFloat?, CGFloat?)])
    func changesAtTheSameTimeEndTheSame(first: CGFloat?, last: CGFloat?) async throws {
        let devices = try await makeDevices()
        let (mac, phone, folder) = (devices.mac, devices.phone, devices.folder)
        try await expect(try await choose(0.2, of: folder, on: mac), of: folder, on: [mac, phone])
        _ = try await choose(first, of: folder, on: mac)
        let expected = try await choose(last, of: folder, on: phone)
        await mac.sync()
        try await expect(expected, of: folder, on: [phone, mac])
    }

    @Test func pictureOutlivesItsSourceAndTheTrash() async throws {
        let devices = try await makeDevices()
        let (mac, phone, folder) = (devices.mac, devices.phone, devices.folder)
        let photo = try await mac.importFile("a.jpg", chunks: 1, vaults)
        _ = try await mac.vault.move(photo.id, into: folder)
        let picture = try await choose(0.2, of: folder, on: mac)
        await mac.sync()
        await phone.sync()
        try await phone.vault.moveToTrash(photo.id)
        try await phone.vault.deletePermanently(photo.id)
        try await phone.vault.moveToTrash(folder)
        await phone.sync()
        await mac.sync()
        _ = try await mac.vault.restore(folder)
        try await expect(picture, of: folder, on: [mac, phone])
    }

    /// The device that chose it may never come back, so the other one removes it too.
    @Test(arguments: [false, true]) func deletedFolderLeavesNothing(chooserIsGone: Bool) async throws {
        let devices = try await makeDevices()
        let (mac, phone, folder) = (devices.mac, devices.phone, devices.folder)
        try await expect(try await choose(0.2, of: folder, on: mac), of: folder, on: [mac, phone])
        if chooserIsGone { await mac.close() }
        try await phone.vault.moveToTrash(folder)
        try await phone.vault.deletePermanently(folder)
        await phone.sync()
        #expect(await cloud.records(in: .thumbnails).isEmpty)
        for device in chooserIsGone ? [phone] : [phone, mac] {
            await device.sync()
            #expect(try await device.vault.thumbnail(of: folder) == nil)
            #expect(try await device.isSettled)
        }
        #expect(await cloud.records(in: .thumbnails).isEmpty)
    }

    /// The locked device does not know about the deletion and sends its picture after it.
    @Test func pictureForDeletedFolderLeavesNothing() async throws {
        let devices = try await makeDevices()
        let (mac, phone, folder) = (devices.mac, devices.phone, devices.folder)
        _ = try await choose(0.2, of: folder, on: mac)
        await mac.engine.attach(nil)
        try await phone.vault.moveToTrash(folder)
        try await phone.vault.deletePermanently(folder)
        await phone.sync()
        await mac.sync()
        #expect(await cloud.records(in: .thumbnails).count == 1)
        await mac.engine.attach(mac.vault)
        await mac.sync()
        #expect(await cloud.records(in: .thumbnails).isEmpty)
    }

    /// Every device sends what it has again, and a removed picture does not come back.
    @Test(arguments: [false, true]) func lostZoneKeepsTheRemoval(oldIsFirst: Bool) async throws {
        let devices = try await makeDevices()
        let (mac, phone, folder) = (devices.mac, devices.phone, devices.folder)
        try await expect(try await choose(0.2, of: folder, on: mac), of: folder, on: [mac, phone])
        _ = try await choose(nil, of: folder, on: mac)
        await mac.sync()
        await cloud.removeZone(.thumbnails)
        let order = oldIsFirst ? [phone, mac] : [mac, phone]
        await order[0].sync()
        try await order[0].engine.uploadAgain()
        try await expect(nil, of: folder, on: order)
    }
}
