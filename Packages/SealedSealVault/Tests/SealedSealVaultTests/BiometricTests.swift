import Foundation
import SealedSealCore
import SealedSealKeychain
import SealedSealStorage
import SealedSealUI
import Testing

@testable import SealedSealVault

/// Unlocking with a key from a made-up Keychain on the real storage.
@Suite(.timeLimit(.minutes(5)), .watchdog) final class BiometricTests {
    private let password = "correct horse battery"
    private let place = TemporaryPlace()
    private let keyStore = FakeKeyStore()
    private let suiteName = "SealedSealVaultTests-\(UUID().uuidString)"

    deinit { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

    private func service(at root: URL? = nil) throws -> StoredVaultService {
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        return StoredVaultService(
            root: root ?? place.root, hasher: FastHasher(),
            biometrics: BiometricKeys(store: keyStore, defaults: defaults))
    }

    /// Locked, with one folder and with the unlocking turned on.
    private func lockedService() async throws -> StoredVaultService {
        let service = try service()
        _ = try await service.createVault(password: password)
        _ = try await service.createFolder(named: "A", in: nil)
        try await service.turnOnBiometrics(password: password)
        await service.lock()
        return service
    }

    private func key(_ service: StoredVaultService) async throws -> BiometricStatus.Key {
        try await service.biometricStatus().key
    }

    private func expectLocked(_ service: StoredVaultService) async {
        await #expect(throws: VaultError.locked) { try await service.children(of: nil) }
    }

    // MARK: On and off

    @Test func turnedOnOnlyWithPassword() async throws {
        let service = try service()
        #expect(try await service.biometricStatus() == .unavailable)
        _ = try await service.createVault(password: password)
        #expect(try await service.biometricStatus() == BiometricStatus(method: .touchID, isReady: true, key: .off))
        await #expect(throws: VaultError.wrongPassword) { try await service.turnOnBiometrics(password: "wrong") }
        #expect(keyStore.keys.isEmpty)
        #expect(try await key(service) == .off)

        await service.lock()
        await #expect(throws: VaultError.biometricsUnavailable) { try await service.unlockWithBiometrics(reason: "r") }
        await #expect(throws: VaultError.locked) { try await service.turnOnBiometrics(password: password) }
        await #expect(throws: VaultError.locked) { try await service.turnOffBiometrics() }
        #expect(keyStore.promptCount == 0)

        try await service.unlock(password: password)
        try await service.turnOnBiometrics(password: password)
        let vaultID = try #require(try VaultStore.storedHeader(at: place.root)).vaultID
        #expect(Array(keyStore.keys.keys) == [vaultID])
        #expect(try await key(service) == .on)

        try await service.turnOffBiometrics()
        #expect(keyStore.keys.isEmpty)
        #expect(try await key(service) == .off)
    }

    @Test func opensVaultAlsoInNewInstance() async throws {
        do { _ = try await lockedService() }
        let service = try service()
        #expect(try await service.biometricStatus().canUnlock)
        try await service.unlockWithBiometrics(reason: "made up reason")
        #expect(try await service.children(of: nil).map(\.name) == ["A"])
        #expect(keyStore.state.withLock { $0.reasons } == ["made up reason"])
    }

    @Test func failedStoringLeavesItOff() async throws {
        let service = try service()
        _ = try await service.createVault(password: password)
        keyStore.set(\.failure, .other(code: -50))
        await #expect(throws: VaultError.storage(code: -50)) { try await service.turnOnBiometrics(password: password) }
        keyStore.set(\.failure, nil)
        #expect(try await key(service) == .off)

        try await service.turnOnBiometrics(password: password)
        keyStore.set(\.failure, .other(code: -50))
        await #expect(throws: VaultError.storage(code: -50)) { try await service.turnOffBiometrics() }
        #expect(try await key(service) == .on)
    }

    @Test func unavailableWithoutSensorOrEntitlement() async throws {
        let plain = StoredVaultService(root: place.root, hasher: FastHasher())
        _ = try await plain.createVault(password: password)
        #expect(try await plain.biometricStatus() == .unavailable)
        await #expect(throws: VaultError.biometricsUnavailable) { try await plain.turnOnBiometrics(password: password) }

        let other = TemporaryPlace()
        let service = try service(at: other.root)
        _ = try await service.createVault(password: password)
        keyStore.set(\.failure, .unsupported)
        #expect(try await service.biometricStatus() == .unavailable)
        keyStore.set(\.failure, nil)
        keyStore.set(\.device, BiometricDevice(method: nil, readiness: .unavailable, enrollment: nil))
        #expect(try await service.biometricStatus() == .unavailable)
        await #expect(throws: VaultError.biometricsUnavailable) {
            try await service.turnOnBiometrics(password: password)
        }
        #expect(keyStore.keys.isEmpty)
    }

    /// For example a closed lid: nothing is lost, only not possible now.
    @Test func passingUnavailabilityKeepsKey() async throws {
        let service = try await lockedService()
        keyStore.set(\.device, BiometricDevice(method: .touchID, readiness: .unavailable, enrollment: nil))
        #expect(try await service.biometricStatus() == BiometricStatus(method: .touchID, isReady: false, key: .on))
        await #expect(throws: VaultError.biometricsUnavailable) { try await service.unlockWithBiometrics(reason: "r") }
        #expect(keyStore.promptCount == 0)
        try await service.unlock(password: password)
        #expect(try await key(service) == .on)
    }

    // MARK: Prompt

    @Test(arguments: [
        (KeyStoreError.cancelled, VaultError.biometricsCancelled), (.notRecognized, .biometricsNotRecognized),
        (.notAllowedNow, .biometricsUnavailable), (.other(code: -7), .storage(code: -7)),
    ])
    func refusalLeavesVaultLockedAndKeyStored(_ refusal: KeyStoreError, _ error: VaultError) async throws {
        let service = try await lockedService()
        keyStore.set(\.refusal, refusal)
        await #expect(throws: error) { try await service.unlockWithBiometrics(reason: "r") }
        await expectLocked(service)
        #expect(try await key(service) == .on)
        keyStore.set(\.refusal, nil)
        try await service.unlockWithBiometrics(reason: "r")
        _ = try await service.children(of: nil)
    }

    /// The prompt closes, and its answer is dropped even if the user was recognized at the last moment.
    @Test(arguments: [nil, KeyStoreError.cancelled])
    func lockEndsPrompt(_ refusal: KeyStoreError?) async throws {
        let service = try await lockedService()
        keyStore.set(\.holdsPrompts, true)
        keyStore.set(\.refusal, refusal)
        let unlocking = Task { try await service.unlockWithBiometrics(reason: "r") }
        while keyStore.promptCount == 0 { try await Task.sleep(for: .milliseconds(1)) }
        #expect(keyStore.cancelCount == 0)
        await service.lock()
        await #expect(throws: VaultError.locked) { try await unlocking.value }
        #expect(keyStore.cancelCount == 1)
        await expectLocked(service)
        #expect(try await key(service) == .on)
    }

    // MARK: Lost key

    @Test(arguments: BiometricLoss.allCases) func lossIsExplainedUntilUnlocking(_ loss: BiometricLoss) async throws {
        let service = try await lockedService()
        keyStore.set(\.keys, [:])
        switch loss {
        case .enrollmentChanged:
            keyStore.set(\.device, BiometricDevice(method: .touchID, readiness: .ready, enrollment: Data([2])))
        case .passcodeRemoved:
            keyStore.set(\.device, BiometricDevice(method: .touchID, readiness: .noPasscode, enrollment: nil))
        case .keyMissing: break
        }
        #expect(try await key(service) == .lost(loss))
        await #expect(throws: VaultError.biometricKeyLost(loss)) { try await service.unlockWithBiometrics(reason: "r") }
        #expect(keyStore.promptCount == 0)
        #expect(try await key(service) == .lost(loss))
        await expectLocked(service)
        try await service.unlock(password: password)
        #expect(try await key(service) == .off)
    }

    @Test func removingAllFingersLosesKey() async throws {
        let service = try await lockedService()
        keyStore.set(\.device, BiometricDevice(method: .touchID, readiness: .notEnrolled, enrollment: nil))
        #expect(try await key(service) == .lost(.enrollmentChanged))
        try await service.unlock(password: password)
        #expect(keyStore.keys.isEmpty)
    }

    /// The system may tell only when the item is read.
    @Test(arguments: [KeyStoreError.notFound, .notRecognized])
    func changedEnrollmentIsFoundOutByPrompt(_ refusal: KeyStoreError) async throws {
        let service = try await lockedService()
        keyStore.set(\.device, BiometricDevice(method: .faceID, readiness: .ready, enrollment: Data([2])))
        keyStore.set(\.refusal, refusal)
        #expect(try await key(service) == .on)
        await #expect(throws: VaultError.biometricKeyLost(.enrollmentChanged)) {
            try await service.unlockWithBiometrics(reason: "r")
        }
        #expect(keyStore.keys.isEmpty)
        #expect(try await key(service) == .lost(.enrollmentChanged))
        try await service.unlock(password: password)
        #expect(try await key(service) == .off)
    }

    /// An update of the system may change the value although nobody touched the enrollment.
    @Test func updateOfSystemKeepsKey() async throws {
        let service = try await lockedService()
        keyStore.set(\.device, BiometricDevice(method: .touchID, readiness: .ready, enrollment: Data([2])))
        #expect(try await key(service) == .on)
        try await service.unlockWithBiometrics(reason: "r")
        await service.lock()
        // The new value is remembered, so this is not taken for a change of the enrollment.
        keyStore.set(\.keys, [:])
        #expect(try await key(service) == .lost(.keyMissing))
    }

    // MARK: The right key

    @Test func newPasswordAndRecoveryKeyKeepItValid() async throws {
        let service = try await lockedService()
        try await service.unlock(password: password)
        try await service.changePassword(from: password, to: "another long password")
        let recoveryKey = try await service.replaceRecoveryKey(password: "another long password")
        await service.lock()
        try await service.unlockWithBiometrics(reason: "r")
        #expect(try await service.children(of: nil).count == 1)
        await service.lock()
        try await service.unlock(recoveryKey: recoveryKey, newPassword: password)
        await service.lock()
        try await service.unlockWithBiometrics(reason: "r")
        #expect(try await service.children(of: nil).count == 1)
    }

    @Test func keyOfAnotherVaultIsNeverUsed() async throws {
        do { _ = try await lockedService() }
        let old = keyStore.keys
        try FileManager.default.removeItem(at: place.root)
        let service = try service()
        _ = try await service.createVault(password: password)
        // The key of the removed vault does not stay on the device.
        #expect(keyStore.keys.isEmpty)
        // Even if it did, it would not be used.
        keyStore.set(\.keys, old)
        #expect(try await key(service) == .off)
        await service.lock()
        await #expect(throws: VaultError.biometricsUnavailable) { try await service.unlockWithBiometrics(reason: "r") }
        #expect(keyStore.promptCount == 0)
    }

    @Test func keyIsNowhereElse() async throws {
        let service = try await lockedService()
        try await service.unlockWithBiometrics(reason: "r")
        let key = try #require(keyStore.keys.values.first)
        for (name, data) in try place.contents() { #expect(data.range(of: key.rawBytes) == nil, "\(name)") }
        let defaults = try #require(UserDefaults(suiteName: suiteName)?.dictionary(forKey: BiometricKeys.defaultsKey))
        #expect(defaults.values.map { $0 as? Data } == [Data([1])])
    }
}
