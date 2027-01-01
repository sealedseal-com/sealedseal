import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import SealedSealUI
import Synchronization
import Testing

@testable import SealedSealSync
@testable import SealedSealVault

/// Emptying the trash through the whole service, with another device of the same vault.
@Suite(.timeLimit(.minutes(5)), .watchdog) struct EmptyTrashTests {
    private let password = "correct horse battery"
    private let cloud = FakeCloud()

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

    private func importFile(
        _ name: String, length: Int = 1000, into folder: FileID? = nil, on device: TestDevice
    ) async throws -> FileID {
        let source = device.place.directory.appending(path: name)
        try Data(repeating: 7, count: length).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        return try await device.service.importFile(at: source, into: folder) { _ in }.id
    }

    private func chunks(of id: FileID) async -> [String] {
        await cloud.names(in: .chunks).filter { $0.hasPrefix(id.hex) }
    }

    /// The phone restores one item and trashes another while the Mac asks. The Mac then deletes without a connection.
    @Test func devicesAgreeAfterwards() async throws {
        let mac = try await makeMac()
        let folder = try await mac.service.createFolder(named: "A", in: nil).id
        let inner = try await mac.service.createFolder(named: "B", in: folder).id
        let nested = try await importFile("nested.mov", into: inner, on: mac)
        let single = try await importFile("single.mov", on: mac)
        let restored = try await importFile("restored.mov", on: mac)
        let late = try await importFile("late.mov", on: mac)
        for id in [folder, single, restored] { try await mac.service.moveToTrash(id) }
        await mac.sync()
        let phone = try await makePhone()
        let contents = try await mac.service.trashContents()
        #expect(contents.items.count == 3 && contents.size == 3000)

        _ = try await phone.service.restore(restored)
        try await phone.service.moveToTrash(late)
        for device in [phone, mac] { await device.sync() }
        mac.cloud.setOffline(true)
        try await mac.service.deletePermanently(contents.items, of: contents)
        #expect(try await mac.service.trash().map(\.id) == [late])
        #expect(try await mac.service.usage().vaultBytes == 2000)
        mac.cloud.setOffline(false)

        for device in [mac, phone, mac] { await device.sync() }
        for device in [mac, phone] {
            #expect(try await device.service.children(of: nil).map(\.id) == [restored])
            #expect(try await device.service.trash().map(\.id) == [late])
        }
        for id in [nested, single] { #expect(await chunks(of: id).isEmpty) }
        for id in [restored, late] { #expect(await !chunks(of: id).isEmpty) }
    }

    @Test func fileWithRunningUploadLeavesNothing() async throws {
        let mac = try await makeMac()
        let isUploading = Mutex(false)
        let isDeleted = Mutex(false)
        await cloud.setBeforeCall { call in
            guard call.operation == .saveChunk else { return }
            isUploading.withLock { $0 = true }
            while !isDeleted.withLock({ $0 }), !Task.isCancelled { await Task.yield() }
        }
        let file = try await importFile("video.mov", length: 13 << 20, on: mac)
        await mac.service.engine?.syncNow()
        while !isUploading.withLock({ $0 }) { await Task.yield() }

        try await mac.service.moveToTrash(file)
        let contents = try await mac.service.trashContents()
        try await mac.service.deletePermanently(contents.items, of: contents)
        isDeleted.withLock { $0 = true }
        for _ in 0..<2 { await mac.sync() }
        #expect(await chunks(of: file).isEmpty)
        let phone = try await makePhone()
        for device in [mac, phone] {
            #expect(try await device.service.children(of: nil).isEmpty)
            #expect(try await device.service.trash().isEmpty)
        }
    }

    /// 2,000 items in batches, with a lock in the middle.
    @Test func lockLeavesRestInTrash() async throws {
        let mac = try await makeMac()
        for _ in 0..<2000 {
            let id = try await mac.service.createFolder(named: "A", in: nil).id
            try await mac.service.moveToTrash(id)
        }
        let contents = try await mac.service.trashContents()
        let batches = stride(from: 0, to: 2000, by: 100).map { Array(contents.items[$0..<$0 + 100]) }
        for batch in batches.prefix(5) { try await mac.service.deletePermanently(batch, of: contents) }
        await mac.service.lock()
        await #expect(throws: VaultError.locked) {
            try await mac.service.deletePermanently(batches[5], of: contents)
        }
        try await mac.service.unlock(password: password)
        #expect(Set(try await mac.service.trash().map(\.id)) == Set(contents.items[500...]))

        for batch in batches { try await mac.service.deletePermanently(batch, of: contents) }
        await mac.sync()
        let phone = try await makePhone()
        for device in [mac, phone] {
            #expect(try await device.service.trash().isEmpty)
            #expect(try await device.service.children(of: nil).isEmpty)
        }
    }
}
