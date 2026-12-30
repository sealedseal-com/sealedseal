import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import SealedSealUI
import Testing

@testable import SealedSealSync
@testable import SealedSealVault

/// The decisions of the user after the vault was removed from iCloud or another account was signed in.
@Suite(.timeLimit(.minutes(5)), .watchdog) struct RemovedVaultTests {
    private let password = "correct horse battery"
    private let cloud = FakeCloud()

    private func importFile(_ name: String, on device: TestDevice) async throws -> CatalogEntry {
        let source = device.place.directory.appending(path: name)
        try Data(repeating: 7, count: 100_000).write(to: source)
        let file = try await device.service.importFile(at: source, into: nil) { _ in }
        await device.sync()
        return file
    }

    private struct Phone {
        var device: TestDevice
        let whole: CatalogEntry
        let released: CatalogEntry
    }

    /// A phone with one file whole and the other one only in iCloud.
    private func makePhone() async throws -> Phone {
        let phone = await TestDevice(cloud, isMac: false)
        _ = try await phone.service.createVault(password: password)
        try await phone.service.startSync()
        let whole = try await importFile("whole.mov", on: phone)
        let released = try await importFile("released.mov", on: phone)
        #expect(try await phone.service.setKeptOnDevice(false, released.id) == 0)
        #expect(try await phone.service.itemsWithMissingContent().isEmpty)
        return Phone(device: phone, whole: whole, released: released)
    }

    private func states(_ files: [CatalogEntry], on device: TestDevice) async throws -> [SealedSealUI.ItemState] {
        var states: [SealedSealUI.ItemState] = []
        for file in files { states.append(try await device.service.status(of: file.id).state) }
        return states
    }

    @Test func vaultIsUploadedAgain() async throws {
        let made = try await makePhone()
        let (phone, whole, released) = (made.device, made.whole, made.released)
        await cloud.removeAllData()
        await phone.sync()
        await phone.waitForState { $0.pause == .removedFromCloud }
        #expect(try await states([whole, released], on: phone) == [.onlyOnThisDevice, .missing])
        #expect(try await phone.service.itemsWithMissingContent().map(\.id) == [released.id])

        try await phone.service.resolveRemovedVault(uploadAgain: true)
        await phone.sync()
        await phone.waitForState { $0.pause == nil && $0.phase == .idle }
        #expect(try await states([whole, released], on: phone) == [.onDevice, .missing])
        #expect(await cloud.records(in: .chunks).count == 1)

        let other = await TestDevice(cloud)
        try await other.service.joinVault(password: password)
        await other.sync()
        #expect(try await other.names() == ["released.mov", "whole.mov"])
        #expect(try await states([whole, released], on: other) == [.onDevice, .notUploadedYet])
    }

    @Test func vaultStaysOnlyOnThisDevice() async throws {
        // The only reference to the service, because another one would keep the lock of the folder over a restart.
        var phone: TestDevice
        let (whole, released): (CatalogEntry, CatalogEntry)
        do {
            let made = try await makePhone()
            (phone, whole, released) = (made.device, made.whole, made.released)
        }
        // Only after a removal.
        try await phone.service.resolveRemovedVault(uploadAgain: false)
        #expect(await phone.service.engine != nil)
        await cloud.removeAllData()
        await phone.sync()
        try await phone.service.resolveRemovedVault(uploadAgain: false)
        #expect(await phone.service.engine == nil)
        await phone.waitForState { $0.phase == .off && $0.pause == nil }

        let calls = await cloud.calls.count
        for _ in 0..<2 {
            #expect(try await states([whole, released], on: phone) == [.onlyOnThisDevice, .missing])
            // It stays listed until the user deletes it.
            #expect(try await phone.service.itemsWithMissingContent().map(\.id) == [released.id])
            await #expect(throws: VaultError.notInCloudYet(files: 1)) {
                try await phone.service.setKeptOnDevice(false, whole.id)
            }
            await phone.restart()
            try await phone.service.unlock(password: password)
        }
        #expect(await cloud.calls.count == calls)
        try await phone.service.moveToTrash(released.id)
        #expect(try await phone.service.itemsWithMissingContent().isEmpty)

        // The keys can be changed again, and the vault can be synchronized again.
        try await phone.service.changePassword(from: password, to: "another long password")
        try await phone.service.startSync()
        await phone.sync()
        #expect(try await phone.service.status(of: whole.id).state == .onDevice)
        #expect(await cloud.records(in: .chunks).count == 1)
    }

    @Test func currentAccountIsUsedAfterDecision() async throws {
        let made = try await makePhone()
        let (phone, whole, released) = (made.device, made.whole, made.released)
        let stranger = await TestDevice(cloud, account: "taken")
        _ = try await stranger.service.createVault(password: password)
        try await stranger.service.startSync()
        await stranger.sync()

        phone.cloud.signIn(to: "taken")
        await phone.sync()
        await phone.waitForState { $0.pause == .otherAccount }
        await #expect(throws: VaultError.cloudVaultExists) { try await phone.service.useCurrentAccount() }
        #expect(await cloud.records(in: .catalog, account: "taken").count == 1)

        phone.cloud.signIn(to: "new")
        // Only the released file; the original account keeps it.
        #expect(try await phone.service.incompleteFileCount() == 1)
        try await phone.service.useCurrentAccount()
        await phone.sync()
        await phone.waitForState { $0.pause == nil && $0.phase == .idle }
        #expect(await cloud.records(in: .chunks, account: "new").count == 1)
        #expect(try await states([whole, released], on: phone) == [.onDevice, .missing])
        #expect(await cloud.records(in: .chunks).count == 2)
    }

    @Test func decisionsNeedOpenVault() async throws {
        let phone = try await makePhone().device
        await phone.service.lock()
        await #expect(throws: VaultError.locked) { try await phone.service.resolveRemovedVault(uploadAgain: true) }
        await #expect(throws: VaultError.locked) { try await phone.service.useCurrentAccount() }
        await #expect(throws: VaultError.locked) { try await phone.service.itemsWithMissingContent() }
        await #expect(throws: VaultError.locked) { try await phone.service.incompleteFileCount() }
    }
}
