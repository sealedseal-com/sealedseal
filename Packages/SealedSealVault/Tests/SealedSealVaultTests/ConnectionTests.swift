import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealUI
import Synchronization
import Testing

@testable import SealedSealSync
@testable import SealedSealVault

/// What the interface learns about files while the sync works.
@Suite(.timeLimit(.minutes(5)), .watchdog) struct ConnectionTests {
    private let password = "correct horse battery"
    private let cloud = FakeCloud()

    private func importFile(_ name: String, on device: TestDevice) async throws -> FileID {
        let source = device.place.directory.appending(path: name)
        try Data(repeating: 3, count: 100_000).write(to: source)
        return try await device.service.importFile(at: source, into: nil) { _ in }.id
    }

    /// Nobody knows after a sign-out whether iCloud still has the content.
    @Test(arguments: [nil, "other"]) func nothingIsReleasedAfterSignOut(_ account: String?) async throws {
        let mac = try await UploadedVault.make(in: cloud, password: password).mac
        let confirmed = try await importFile("a.mov", on: mac)
        await mac.sync()
        #expect(try await mac.service.status(of: confirmed).state == .onDevice)

        mac.cloud.signIn(to: account)
        await mac.sync()
        let new = try await importFile("b.mov", on: mac)
        await mac.sync()
        await #expect(throws: VaultError.cloudNotChecked) {
            _ = try await mac.service.setKeptOnDevice(false, confirmed)
        }
        await #expect(throws: VaultError.notInCloudYet(files: 1)) {
            _ = try await mac.service.setKeptOnDevice(false, new)
        }
        for id in [confirmed, new] {
            let reader = try await mac.service.openContent(id)
            #expect(try await reader.read(0..<reader.length) == Data(repeating: 3, count: 100_000))
        }
    }

    @Test func statusShowsRunningUpload() async throws {
        let mac = try await UploadedVault.make(in: cloud, password: password).mac
        let file = try await importFile("a.mov", on: mac)
        let isOpen = Mutex(false)
        await cloud.setBeforeCall { call in
            while call.operation == .saveChunk, !isOpen.withLock({ $0 }), !Task.isCancelled { await Task.yield() }
        }
        #expect(try await mac.service.status(of: file).state == .waitingForUpload)
        await mac.service.engine?.syncNow()
        while await mac.service.engine?.transfers.isEmpty == true { await Task.yield() }
        #expect(try await mac.service.status(of: file).state == .uploading(percent: 0))
        isOpen.withLock { $0 = true }
        await mac.service.engine?.waitUntilIdle()
        #expect(try await mac.service.status(of: file).state == .onDevice)
        await mac.waitForState { $0.progress.isEmpty && $0.waitingBytes == 0 && $0.phase == .idle }

        let phone = await TestDevice(cloud, isMac: false)
        try await phone.service.joinVault(password: password)
        await phone.sync()
        isOpen.withLock { $0 = false }
        await cloud.setBeforeCall { call in
            while call.operation == .loadChunk, !isOpen.withLock({ $0 }), !Task.isCancelled { await Task.yield() }
        }
        // Nothing else starts the download.
        _ = try await phone.service.setKeptOnDevice(true, file)
        // The interface asks for the status when the state changes.
        await phone.waitForState { $0.downloadProgress[file] == 0 }
        #expect(try await phone.service.status(of: file).state == .downloading(percent: 0))
        isOpen.withLock { $0 = true }
        await phone.waitForState { $0.downloadProgress.isEmpty && $0.phase == .idle }
        await phone.service.engine?.waitUntilIdle()
        #expect(try await phone.service.status(of: file).state == .onDevice)
    }
}
