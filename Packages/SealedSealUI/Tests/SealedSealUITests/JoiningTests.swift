import Foundation
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

@MainActor @Suite struct JoiningTests {
    private struct WrongPhase: Error {}

    private let password = "correct horse battery"
    private let newPassword = "another long password"

    private func startedModel(_ service: any VaultService) async -> AppModel {
        let model = AppModel(service: service)
        await model.start()
        return model
    }

    private func joinModel(_ model: AppModel) throws -> JoinModel {
        guard case .join(let join) = model.phase else { throw WrongPhase() }
        return join
    }

    private func recoveryModel(_ model: AppModel) throws -> RecoveryModel {
        try joinModel(model).forgotPassword()
        guard case .joinRecovery(let recovery) = model.phase else { throw WrongPhase() }
        return recovery
    }

    private func isUnlocked(_ model: AppModel) -> Bool {
        if case .unlocked = model.phase { true } else { false }
    }

    private func vaultInCloud() async throws -> (InMemoryVaultService, RecoveryKeyCode) {
        let service = InMemoryVaultService()
        let key = try #require(RecoveryKeyCode(rawBytes: Data(0..<32)))
        await service.setCloudVault(.found, password: password, recoveryKey: key)
        return (service, key)
    }

    @Test func setupOffersFoundVault() async throws {
        let service = InMemoryVaultService()
        await service.setCloudVault(.found, password: password)
        _ = try joinModel(await startedModel(service))

        for state in [CloudVaultState.none, .noAccount] {
            await service.setCloudVault(state)
            guard case .setup = await startedModel(service).phase else { throw WrongPhase() }
        }

        await service.setCloudVault(.unknown)
        let model = await startedModel(service)
        guard case .cloudUnknown = model.phase else { throw WrongPhase() }
        model.createVaultAnyway()
        guard case .setup = model.phase else { throw WrongPhase() }
    }

    @Test func tryAgainFindsVault() async throws {
        let service = InMemoryVaultService()
        await service.setFailure(.cloud(code: 1), for: .cloud)
        let model = await startedModel(service)
        guard case .cloudUnknown = model.phase else { throw WrongPhase() }
        await service.setFailure(nil, for: .cloud)
        await service.setCloudVault(.found, password: password)
        await model.start()
        _ = try joinModel(model)
    }

    /// iCloud is not asked, so an open without a connection does not wait for it.
    @Test func localVaultIsNotReplaced() async throws {
        let service = InMemoryVaultService(password: password)
        await service.setCloudVault(.found, password: newPassword)
        guard case .locked = await startedModel(service).phase else { throw WrongPhase() }
    }

    @Test func passwordJoins() async throws {
        let (service, _) = try await vaultInCloud()
        let model = await startedModel(service)
        let join = try joinModel(model)
        #expect(!join.canSubmit)
        join.password = "wrong"
        await join.submit()
        #expect(join.error == .wrongPassword)
        #expect(join.password.isEmpty)
        #expect(try await !service.vaultExists())
        join.password = password
        await join.submit()
        #expect(isUnlocked(model))
        #expect(join.password.isEmpty)
    }

    @Test func recoveryKeyJoinsWithNewPassword() async throws {
        let (service, key) = try await vaultInCloud()
        let model = await startedModel(service)
        try recoveryModel(model).cancel()
        let recovery = try recoveryModel(model)
        recovery.keyText = key.text
        recovery.newPassword.password = newPassword
        recovery.newPassword.confirmation = newPassword
        await recovery.submit()
        #expect(isUnlocked(model))
        await service.lock()
        try await service.unlock(password: newPassword)
    }

    /// The vault may already be on this device, so its password is what to ask for.
    @Test func lockDuringJoiningWins() async throws {
        let (vault, _) = try await vaultInCloud()
        let service = SlowVaultService(vault)
        let model = await startedModel(service)
        let join = try joinModel(model)
        join.password = password
        let submitting = Task { await join.submit() }
        await service.waitUntilStarted()
        let locking = model.beginLocking()
        #expect(join.password.isEmpty)
        await locking.value
        await service.finish()
        await submitting.value
        guard case .locked = model.phase else { throw WrongPhase() }
        await #expect(throws: VaultError.locked) { try await vault.children(of: nil) }
    }

    @Test func lockDropsTypedSecrets() async throws {
        let (service, key) = try await vaultInCloud()
        let model = await startedModel(service)
        let recovery = try recoveryModel(model)
        recovery.keyText = key.text
        recovery.newPassword.password = newPassword
        await model.lock()
        #expect(recovery.keyText.isEmpty)
        #expect(recovery.newPassword == NewPassword())
    }

    @Test func vaultRemovedMeanwhileLeadsToSetup() async throws {
        let (service, _) = try await vaultInCloud()
        let model = await startedModel(service)
        let join = try joinModel(model)
        await service.setCloudVault(.none)
        join.password = password
        await join.submit()
        guard case .setup = model.phase else { throw WrongPhase() }
    }
}
