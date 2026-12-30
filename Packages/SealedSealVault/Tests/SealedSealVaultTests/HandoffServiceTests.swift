import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealKeychain
import SealedSealStorage
import SealedSealUI
import Testing

@testable import SealedSealVault

/// The app side of the share extension on the real storage: the description of the vault and taking files over.
@Suite(.timeLimit(.minutes(5)), .watchdog) final class HandoffServiceTests {
    private let password = "correct horse battery"
    private let place = TemporaryPlace()
    private let keyStore = FakeKeyStore()
    private let suiteName = "SealedSealVaultTests-\(UUID().uuidString)"
    private var container: URL { place.directory.appending(path: "Group/Handoff", directoryHint: .isDirectory) }

    deinit { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

    private func service(hasContainer: Bool = true, cloud: FakeDevice? = nil) throws -> StoredVaultService {
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        return StoredVaultService(
            root: place.root, hasher: FastHasher(), biometrics: BiometricKeys(store: keyStore, defaults: defaults),
            cloud: cloud, handoff: hasContainer ? container : nil, defaults: defaults)
    }

    /// Unlocked and with a key in the made-up Keychain, as the extension needs it.
    private func openService(cloud: FakeDevice? = nil) async throws -> StoredVaultService {
        let service = try service(cloud: cloud)
        _ = try await service.createVault(password: password)
        try await service.turnOnBiometrics(password: password)
        return service
    }

    private var descriptor: HandoffDescriptor? { HandoffDescriptor.read(from: container) }

    /// Does what the extension does, only with what the app has given it.
    private func share(_ names: [String]) async throws {
        let vaultID = try #require(descriptor).vaultID
        let writer = HandoffWriter(
            container: container, vaultID: vaultID, vaultKey: try #require(keyStore.keys[vaultID]))
        defer { writer.close() }
        for name in names {
            let source = place.directory.appending(path: "source")
            try Data(name.utf8).write(to: source)
            try await writer.write(source, named: name)
        }
    }

    private func ready() throws -> [URL] {
        let folder = container.appending(path: try #require(descriptor).vaultID.uuidString.lowercased())
        return try FileManager.default.contentsOfDirectory(
            at: folder.appending(path: "ready"), includingPropertiesForKeys: nil)
    }

    private func names(_ service: StoredVaultService) async throws -> [String] {
        try await service.children(of: nil).map(\.name)
    }

    // MARK: Description of the vault

    @Test func descriptorFollowsBiometrics() async throws {
        let service = try service()
        _ = try await service.biometricStatus()
        #expect(descriptor == nil)
        _ = try await service.createVault(password: password)
        let vaultID = try #require(try VaultStore.storedHeader(at: place.root)).vaultID
        #expect(descriptor == HandoffDescriptor(vaultID: vaultID, isBiometricsOn: false))
        try await service.turnOnBiometrics(password: password)
        #expect(descriptor == HandoffDescriptor(vaultID: vaultID, isBiometricsOn: true))
        try await service.turnOffBiometrics()
        #expect(descriptor == HandoffDescriptor(vaultID: vaultID, isBiometricsOn: false))

        // The lock screen finds out that the key is lost.
        try await service.turnOnBiometrics(password: password)
        await service.lock()
        try keyStore.removeAllKeys()
        _ = try await service.biometricStatus()
        #expect(descriptor == HandoffDescriptor(vaultID: vaultID, isBiometricsOn: false))
    }

    /// The app was updated and its vault only unlocked.
    @Test func unlockDescribesExistingVault() async throws {
        do { _ = try await service(hasContainer: false).createVault(password: password) }
        #expect(descriptor == nil)
        let service = try service()
        try await service.unlock(password: password)
        #expect(descriptor != nil)
    }

    @Test func descriptionOfRemovedVaultGoesAway() async throws {
        do { _ = try await openService() }
        try FileManager.default.removeItem(at: place.root)
        _ = try await service().biometricStatus()
        #expect(descriptor == nil)
    }

    // MARK: Taking over

    @Test func unlockTakesOverHandoff() async throws {
        let service = try await openService()
        await service.lock()
        try await share(["a.txt", "b.txt"])
        try await service.unlockWithBiometrics(reason: "r")
        // Not asked for: the unlocking has started it.
        #expect(try await service.takeOver?.value == [])
        #expect(try await names(service) == ["a.txt", "b.txt"])
        #expect(try ready().isEmpty)
        for await state in service.syncStates {
            #expect(state.catalogVersion > 0)
            break
        }
    }

    /// The app stays unlocked while the user shares files from another one.
    @Test func openVaultTakesOverWhenAsked() async throws {
        let service = try await openService()
        for name in ["a.txt", "b.txt"] {
            try await share([name])
            #expect(try await service.takeOverSharedFiles().isEmpty)
        }
        #expect(try await names(service) == ["a.txt", "b.txt"])
    }

    @Test func simultaneousCallsAddFilesOnce() async throws {
        let service = try await openService()
        try await share((0..<5).map { "\($0).txt" })
        async let first = service.takeOverSharedFiles()
        async let second = service.takeOverSharedFiles()
        #expect(try await first + second == [])
        #expect(try await names(service).count == 5)
    }

    @Test func problemIsReportedUntilItIsGone() async throws {
        let service = try await openService()
        try await share(["a.txt"])
        let entry = try #require(try ready().first).appending(path: "entry")
        let sealed = try Data(contentsOf: entry)
        try (Data([99]) + sealed.dropFirst()).write(to: entry)
        for _ in 0..<2 { #expect(try await service.takeOverSharedFiles() == [.newerVersion]) }
        try (sealed.dropLast() + Data([sealed.last! ^ 1])).write(to: entry)
        #expect(try await service.takeOverSharedFiles() == [.damaged])
        try sealed.write(to: entry)
        #expect(try await service.takeOverSharedFiles() == [])
        #expect(try await names(service) == ["a.txt"])
    }

    @Test func lockStopsTakeOver() async throws {
        let service = try await openService()
        let all = (0..<30).map { "\($0).txt" }
        try await share(all)
        let running = Task { try await service.takeOverSharedFiles() }
        while try ready().count == all.count { await Task.yield() }
        await service.lock()
        let result = await running.result
        let left = try ready().count
        switch result {
        // It was quicker than the lock.
        case .success: #expect(left == 0)
        case .failure(let error): #expect(error as? VaultError == .locked)
        }
        await #expect(throws: VaultError.locked) { try await service.takeOverSharedFiles() }
        #expect(try ready().count == left)

        try await service.unlock(password: password)
        #expect(try await service.takeOverSharedFiles().isEmpty)
        #expect(Set(try await names(service)) == Set(all))
        #expect(try await names(service).count == all.count)
    }

    @Test func takenOverFileIsSentToCloud() async throws {
        let cloud = FakeCloud()
        let service = try await openService(cloud: await cloud.device(account: FakeCloud.defaultAccount))
        try await service.startSync()
        try await share(["a.txt"])
        #expect(try await service.takeOverSharedFiles().isEmpty)
        await service.engine?.syncNow()
        await service.engine?.waitUntilIdle()
        let file = try #require(try await service.children(of: nil).first)
        #expect(try await service.status(of: file.id).state == .onDevice)
        await service.engine?.stop()
    }

    @Test func withoutContainerNothingChanges() async throws {
        let service = try service(hasContainer: false)
        _ = try await service.createVault(password: password)
        try await service.turnOnBiometrics(password: password)
        await service.lock()
        try await service.unlock(password: password)
        #expect(try await service.takeOverSharedFiles().isEmpty)
        #expect(await service.takeOver == nil)
        #expect(!FileManager.default.fileExists(atPath: container.path))
    }

    // MARK: Reading the key

    /// The share extension links only this target. Nothing in it may be able to change the key of the app.
    @Test func readerNeverDeletesKey() throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Sources/SealedSealKeychain").standardizedFileURL
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let source = try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        #expect(source.contains("SecItemCopyMatching"))
        for call in ["SecItemDelete", "SecItemAdd", "SecItemUpdate", "stateHash", "evaluatedPolicyDomainState"] {
            #expect(!source.contains(call))
        }
    }
}
