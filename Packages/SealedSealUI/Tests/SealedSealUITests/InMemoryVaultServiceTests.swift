import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import SealedSealUI
import Testing

@Suite struct InMemoryVaultServiceTests {
    private func unlockedVault() async throws -> InMemoryVaultService {
        let vault = InMemoryVaultService(password: "correct")
        try await vault.unlock(password: "correct")
        return vault
    }

    @Test func decisionsAboutRemovedVault() async throws {
        let vault = try await unlockedVault()
        let file = try await vault.addFile(named: "a.jpg", content: Data([1]))
        var state = SyncState()
        (state.phase, state.pause) = (.idle, .removedFromCloud)
        vault.setSyncState(state)
        await vault.setState(.missing, of: file.id)
        #expect(try await vault.itemsWithMissingContent() == [file])
        // It belongs to another state.
        try await vault.useCurrentAccount()
        var states = vault.syncStates.makeAsyncIterator()
        #expect(await states.next() == state)
        try await vault.resolveRemovedVault(uploadAgain: true)
        state.pause = nil
        #expect(await states.next() == state)

        state.pause = .otherAccount
        vault.setSyncState(state)
        await vault.setCloudVault(.found)
        await #expect(throws: VaultError.cloudVaultExists) { try await vault.useCurrentAccount() }
        state.pause = .removedFromCloud
        vault.setSyncState(state)
        try await vault.resolveRemovedVault(uploadAgain: false)
        #expect(await states.next() == SyncState())
    }

    @Test func createsLocksAndUnlocks() async throws {
        let vault = InMemoryVaultService()
        #expect(try await !vault.vaultExists())
        await #expect(throws: VaultError.vaultNotFound) { try await vault.unlock(password: "a") }
        let key = try await vault.createVault(password: "a")
        #expect(try await vault.vaultExists())
        await #expect(throws: VaultError.vaultAlreadyExists) { try await vault.createVault(password: "b") }

        await vault.lock()
        await #expect(throws: VaultError.locked) { try await vault.children(of: nil) }
        await #expect(throws: VaultError.wrongPassword) { try await vault.unlock(password: "b") }
        try await vault.unlock(recoveryKey: key, newPassword: "b")
        await vault.lock()
        await #expect(throws: VaultError.wrongPassword) { try await vault.unlock(password: "a") }
        try await vault.unlock(password: "b")
    }

    @Test func wrongRecoveryKeyKeepsPassword() async throws {
        let vault = InMemoryVaultService(password: "a")
        let other = try #require(RecoveryKeyCode(rawBytes: Data(count: 32)))
        await #expect(throws: VaultError.wrongRecoveryKey) {
            try await vault.unlock(recoveryKey: other, newPassword: "b")
        }
        try await vault.unlock(password: "a")
    }

    @Test func foldersFollowRules() async throws {
        let vault = try await unlockedVault()
        let outer = try await vault.createFolder(named: " Smlouvy ", in: nil)
        let inner = try await vault.createFolder(named: "2025", in: outer.id)
        let file = try await vault.addFile(named: "a.pdf", content: Data([1]), into: inner.id)
        let second = try await vault.addFile(named: "A.PDF", content: Data([2]), into: inner.id)
        #expect(outer.name == "Smlouvy")
        #expect(second.name == "A 2.PDF")
        #expect(try await vault.path(to: file.id).map(\.name) == ["Smlouvy", "2025"])
        await #expect(throws: VaultError.wouldCreateCycle) { try await vault.move(outer.id, into: inner.id) }
        await #expect(throws: VaultError.notAFolder) { try await vault.move(second.id, into: file.id) }
        await #expect(throws: VaultError.invalidName) { try await vault.rename(file.id, to: "a/b") }
        _ = try await vault.move(file.id, into: nil)
        #expect(try await vault.children(of: nil).map(\.name) == ["a.pdf", "Smlouvy"])
    }

    @Test func trashRestoresAndDeletes() async throws {
        let vault = try await unlockedVault()
        let folder = try await vault.createFolder(named: "Folder", in: nil)
        let file = try await vault.addFile(named: "a.txt", content: Data([1, 2]), into: folder.id)
        await #expect(throws: VaultError.itemNotFound) { try await vault.deletePermanently(file.id) }
        try await vault.moveToTrash(file.id)
        #expect(try await vault.children(of: folder.id).isEmpty)
        try await vault.moveToTrash(folder.id)
        #expect(try await vault.trash().count == 2)
        #expect(try await vault.restore(file.id).parentID == nil)
        #expect(try await vault.usage().vaultBytes == 2)
        _ = try await vault.move(file.id, into: nil)
        try await vault.deletePermanently(folder.id)
        #expect(try await vault.trash().isEmpty)
        #expect(try await vault.children(of: nil).map(\.id) == [file.id])
    }

    @Test func importsAndExports() async throws {
        let vault = try await unlockedVault()
        let directory = FileManager.default.testDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "note.txt")
        let content = Data("made up".utf8)
        try content.write(to: source)

        let entry = try await vault.importFile(at: source, into: nil) { _ in }
        #expect(entry.kind == .text)
        let target = directory.appending(path: "copy.txt")
        try await vault.export(entry.id, to: target)
        #expect(try Data(contentsOf: target) == content)

        await vault.setFailure(.diskFull, for: .importFile)
        await #expect(throws: VaultError.diskFull) { try await vault.importFile(at: source, into: nil) { _ in } }
        #expect(try await vault.children(of: nil).count == 1)
        let unsupported = directory.appending(path: "a.docx")
        await #expect(throws: VaultError.unsupportedType) {
            try await vault.importFile(at: unsupported, into: nil) { _ in }
        }
    }

    @Test func readsRangesUntilLocked() async throws {
        let vault = try await unlockedVault()
        let content = Data((0..<5000).map { UInt8(truncatingIfNeeded: $0) })
        let file = try await vault.addFile(named: "a.mov", content: content)
        let reader = try await vault.openContent(file.id)
        #expect(reader.length == 5000)
        #expect(try await reader.read(0..<5000) == content)
        #expect(try await reader.read(1500..<2600) == content.subdata(in: 1500..<2600))
        await #expect(throws: VaultError.invalidRange) { try await reader.read(4999..<5001) }
        await vault.damageChunk(2, of: file.id)
        #expect(try await reader.read(0..<2048).count == 2048)
        await #expect(throws: VaultError.contentDamaged(chunk: 2)) { try await reader.read(0..<2049) }
        await vault.lock()
        try await vault.unlock(password: "correct")
        await #expect(throws: VaultError.locked) { try await reader.read(0..<1) }
    }

    @Test func usageFollowsStatus() async throws {
        let vault = try await unlockedVault()
        let states: [ItemState] = [.onDevice, .partial(percent: 68), .inCloudOnly, .missing]
        for state in states {
            let file = try await vault.addFile(named: "a.mov", content: Data(count: 3000))
            await vault.setState(state, of: file.id, localChunks: state == states[1] ? 2 : 0)
        }
        #expect(try await vault.usage() == StorageUsage(vaultBytes: 12_000, localBytes: 3000 + 2048))
        let partial = try #require(try await vault.children(of: nil).first { $0.name == "a 2.mov" })
        let reader = try await vault.openContent(partial.id)
        #expect(try await reader.read(0..<2048).count == 2048)
        await #expect(throws: VaultError.contentNotLocal) { try await reader.read(0..<2049) }
    }

    @Test func modesFollowRulesOfStorage() async throws {
        let vault = try await unlockedVault()
        let folder = try await vault.createFolder(named: "A", in: nil)
        let safe = try await vault.addFile(named: "a.mov", content: Data(count: 10), into: folder.id)
        let waiting = try await vault.addFile(named: "b.mov", content: Data(count: 10), into: folder.id)
        await vault.setState(.waitingForUpload, of: waiting.id)
        await #expect(throws: VaultError.notInCloudYet(files: 1)) { try await vault.removeFromDevice(waiting.id) }
        #expect(try await vault.removeFromDevice(folder.id) == 1)
        #expect(try await vault.status(of: safe.id) == ItemStatus(state: .inCloudOnly))

        try await vault.setMode(.alwaysOffline, of: folder.id)
        let inherited = ItemStatus(state: .onDevice, mode: .alwaysOffline, source: .folder(folder.id))
        #expect(try await vault.status(of: safe.id) == inherited)
        #expect(try await vault.removeFromDevice(folder.id) == 0)
        #expect(try await vault.status(of: safe.id) == inherited)
        try await vault.setMode(.alwaysOnline, of: safe.id)
        #expect(
            try await vault.status(of: safe.id) == ItemStatus(state: .inCloudOnly, mode: .alwaysOnline, source: .own))
        // Automatic is a choice of its own only against a folder.
        try await vault.setMode(.automatic, of: safe.id)
        #expect(try await vault.status(of: safe.id) == ItemStatus(state: .inCloudOnly, source: .own))
        try await vault.setMode(.automatic, of: folder.id)
        try await vault.setMode(.automatic, of: safe.id)
        #expect(try await vault.status(of: safe.id) == ItemStatus(state: .inCloudOnly))
        #expect(try await vault.status(of: waiting.id) == ItemStatus(state: .waitingForUpload))
    }

    /// As in the stored vault, also when the folder has the mode already.
    @Test(arguments: StorageMode.allCases, StorageMode.allCases)
    func folderGivesModeToEverythingInIt(from before: StorageMode, to mode: StorageMode) async throws {
        let vault = try await unlockedVault()
        let folder = try await vault.createFolder(named: "A", in: nil).id
        let outside = try await vault.addFile(named: "b.mov", content: Data(count: 10)).id
        try await vault.setMode(.alwaysOffline, of: outside)
        try await vault.setMode(before, of: folder)
        var inside: [FileID] = []
        for nestedMode in StorageMode.allCases {
            let nested = try await vault.createFolder(named: "B", in: folder).id
            try await vault.setMode(nestedMode, of: nested)
            inside.append(nested)
            for (parent, fileMode) in [folder, nested].flatMap({ id in StorageMode.allCases.map { (id, $0) } }) {
                let file = try await vault.addFile(named: "a.mov", content: Data(count: 10), into: parent).id
                try await vault.setMode(fileMode, of: file)
                #expect(try await vault.status(of: file).mode == fileMode)
                inside.append(file)
            }
        }
        let waiting = inside[1]
        await vault.setState(.waitingForUpload, of: waiting)
        try await vault.setMode(mode, of: folder)
        for id in inside {
            let status = try await vault.status(of: id)
            #expect(status.mode == mode && status.source == (mode == .automatic ? .device : .folder(folder)))
        }
        #expect(try await vault.status(of: waiting).state == .waitingForUpload)
        #expect(try await vault.status(of: outside).source == .own)

        let another: StorageMode = mode == .alwaysOffline ? .alwaysOnline : .alwaysOffline
        try await vault.setMode(another, of: inside[2])
        #expect(try await vault.status(of: inside[2]).mode == another)
        #expect(try await vault.status(of: inside[3]).mode == mode)
        try await vault.setMode(mode, of: folder)
        #expect(try await vault.status(of: inside[2]).mode == mode)
    }

    @Test func damagedFileIsNotExported() async throws {
        let vault = try await unlockedVault()
        let file = try await vault.addFile(named: "a.mov", content: Data(count: 3000))
        await vault.damageChunk(1, of: file.id)
        let target = FileManager.default.testDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: target) }
        await #expect(throws: VaultError.contentDamaged(chunk: 1)) { try await vault.export(file.id, to: target) }
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }

    @Test func cancelledImportLeavesNothing() async throws {
        let vault = try await unlockedVault()
        let source = FileManager.default.testDirectory.appending(path: UUID().uuidString + ".txt")
        try Data("made up".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await vault.importFile(at: source, into: nil) { _ in }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try await vault.children(of: nil).isEmpty)
    }

    @Test func biometricsFollowRulesOfVault() async throws {
        let password = "made up password"
        let service = InMemoryVaultService(password: password)
        await service.setBiometrics(BiometricStatus(method: .faceID, isReady: true, key: .off))
        await #expect(throws: VaultError.locked) { try await service.turnOnBiometrics(password: password) }
        await #expect(throws: VaultError.biometricsUnavailable) { try await service.unlockWithBiometrics(reason: "r") }
        try await service.unlock(password: password)
        await #expect(throws: VaultError.wrongPassword) { try await service.turnOnBiometrics(password: "wrong") }
        try await service.turnOnBiometrics(password: password)
        await service.lock()
        try await service.unlockWithBiometrics(reason: "r")
        _ = try await service.children(of: nil)
        await service.lock()

        await service.holdPrompts()
        let unlocking = Task { try await service.unlockWithBiometrics(reason: "r") }
        while await service.promptCount < 2 { try await Task.sleep(for: .milliseconds(1)) }
        await service.lock()
        await #expect(throws: VaultError.locked) { try await unlocking.value }
        await #expect(throws: VaultError.locked) { try await service.children(of: nil) }

        await service.answerPrompts()
        await service.setFailure(.biometricKeyLost(.keyMissing), for: .biometrics)
        await #expect(throws: VaultError.biometricKeyLost(.keyMissing)) {
            try await service.unlockWithBiometrics(reason: "r")
        }
        #expect(await service.biometricStatus().key == .lost(.keyMissing))
        try await service.unlock(password: password)
        #expect(await service.biometricStatus().key == .off)
    }
}
