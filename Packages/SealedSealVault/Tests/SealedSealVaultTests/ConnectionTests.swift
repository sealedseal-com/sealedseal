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
            _ = try await mac.service.removeFromDevice(confirmed)
        }
        await #expect(throws: VaultError.notInCloudYet(files: 1)) {
            _ = try await mac.service.removeFromDevice(new)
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
        try await phone.service.setMode(.alwaysOffline, of: file)
        // The interface asks for the status when the state changes.
        await phone.waitForState { $0.downloadProgress[file] == 0 }
        #expect(try await phone.service.status(of: file).state == .downloading(percent: 0))
        isOpen.withLock { $0 = true }
        await phone.waitForState { $0.downloadProgress.isEmpty && $0.phase == .idle }
        await phone.service.engine?.waitUntilIdle()
        #expect(try await phone.service.status(of: file).state == .onDevice)
    }

    /// With the settings of a new or updated app and files just over and under the limit.
    @Test func largeFileWaitsForWiFi() async throws {
        let daemon = await FakeDaemon(cloud)
        daemon.setCellular(.waits)
        var phone = await TestDevice(cloud, isMac: false, daemon: daemon)
        await phone.service.networkChanged(to: .cellular)
        _ = try await phone.service.createVault(password: password)
        try await phone.service.startSync()
        func importFile(_ name: String, _ length: Int) async throws -> FileID {
            let source = phone.place.directory.appending(path: name)
            try Data(repeating: 3, count: length).write(to: source)
            return try await phone.service.importFile(at: source, into: nil) { _ in }.id
        }
        /// The bytes are sent before iCloud has confirmed the file. The time limit of the suite ends the waiting.
        func arrives(_ id: FileID) async throws {
            while try await phone.service.status(of: id).state != .onDevice {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let large = [try await importFile("a.mov", 50_000_001), try await importFile("b.mov", 50_000_001)]
        let small = try await importFile("c.mov", 50_000_000)
        await phone.service.engine?.syncNow()
        await phone.waitForState { $0.waitingForWiFi == Set(large) && $0.waitingBytes == $0.wifiBytes }
        // Nothing else is left, so the status bar speaks of Wi-Fi.
        await phone.waitForState { $0.waitingForWiFi == Set(large) && $0.waitingChanges == 0 }
        for id in large { #expect(try await phone.service.status(of: id).state == .waitingForWiFi) }
        try await arrives(small)

        try await phone.service.uploadOverCellular([large[0]])
        await phone.waitForState { $0.waitingForWiFi == [large[1]] && $0.waitingBytes == $0.wifiBytes }
        try await arrives(large[0])
        #expect(try await phone.service.status(of: large[1]).state == .waitingForWiFi)

        // The next start still has the setting, and turning it off lets the file go.
        await phone.restart()
        await phone.service.networkChanged(to: .cellular)
        try await phone.service.unlock(password: password)
        await phone.service.engine?.syncNow()
        await phone.waitForState { $0.waitingForWiFi == [large[1]] }
        await phone.service.setLargeFilesWaitForWiFi(false)
        await phone.waitForState { $0.waitingForWiFi.isEmpty && $0.waitingBytes == 0 && $0.phase == .idle }
        try await arrives(large[1])
    }

    /// A file and its folder say that they move only after the first progress, and not without a connection.
    @Test func statusSaysWhetherUploadMoves() async throws {
        let mac = try await UploadedVault.make(in: cloud, password: password).mac
        let folder = try await mac.service.createFolder(named: "A", in: nil).id
        let source = mac.place.directory.appending(path: "a.mov")
        try Data(repeating: 3, count: 100_000).write(to: source)
        let file = try await mac.service.importFile(at: source, into: folder) { _ in }.id
        let (parts, part) = AsyncStream<Double>.makeStream()
        await cloud.setDuringTransfer { _, progress in
            for await part in parts { progress(part) }
            try Task.checkCancellation()
        }
        func isMoving() async throws -> [Bool] {
            [try await mac.service.status(of: file).isMoving, try await mac.service.status(of: folder).isMoving]
        }
        await mac.service.engine?.syncNow()
        while await mac.service.engine?.transfers.isEmpty == true { await Task.yield() }
        #expect(try await mac.service.status(of: folder).state == .uploading(percent: 0))
        #expect(try await isMoving() == [false, false])
        part.yield(0.5)
        await mac.waitForState { $0.moving == [file] }
        #expect(try await isMoving() == [true, true])

        // The last progress is from a moment ago, but nothing can move now.
        await mac.service.syncStatus.update { $0.pause = .offline }
        #expect(try await isMoving() == [false, false])
        part.finish()
        await mac.service.engine?.waitUntilIdle()
        await mac.waitForState { $0.moving.isEmpty && $0.waitingBytes == 0 && $0.phase == .idle }
        #expect(try await mac.service.status(of: file).state == .onDevice)
        #expect(try await isMoving() == [false, false])
        _ = await mac.service.lock()
        await #expect(throws: VaultError.locked) { _ = try await mac.service.status(of: folder) }
    }
}
