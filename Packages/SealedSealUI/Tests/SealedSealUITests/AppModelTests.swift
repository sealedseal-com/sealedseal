import Foundation
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

@MainActor @Suite struct AppModelTests {
    private let password = "correct horse battery"

    private func startedModel(_ service: InMemoryVaultService) async -> AppModel {
        let model = AppModel(service: service)
        await model.start()
        return model
    }

    private func unlockModel(_ model: AppModel) throws -> UnlockModel {
        guard case .locked(let unlock) = model.phase else { throw WrongPhase() }
        return unlock
    }

    private func recoveryModel(_ model: AppModel) throws -> RecoveryModel {
        try unlockModel(model).forgotPassword()
        guard case .recovery(let recovery) = model.phase else { throw WrongPhase() }
        return recovery
    }

    private func isUnlocked(_ model: AppModel) -> Bool {
        if case .unlocked = model.phase { true } else { false }
    }

    private struct WrongPhase: Error {}

    @Test func setupLeadsThroughRecoveryKeyToUnlockedVault() async throws {
        let service = InMemoryVaultService()
        let model = await startedModel(service)
        guard case .setup(let setup) = model.phase else { throw WrongPhase() }
        await setup.submit()
        #expect(try await !service.vaultExists())

        setup.newPassword.password = password
        setup.newPassword.confirmation = password
        await setup.submit()
        #expect(setup.newPassword == NewPassword())
        guard case .recoveryKey(let recoveryKey) = model.phase else { throw WrongPhase() }
        #expect(await service.currentRecoveryKey() == recoveryKey.key)

        recoveryKey.confirm()
        #expect(!isUnlocked(model))
        recoveryKey.isWrittenDown = true
        recoveryKey.confirm()
        #expect(isUnlocked(model))

        await model.lock()
        let unlock = try unlockModel(model)
        await #expect(throws: VaultError.locked) { try await service.children(of: nil) }
        unlock.password = password
        await unlock.submit()
        #expect(isUnlocked(model))
    }

    @Test func failedSetupCanBeRepeated() async throws {
        let service = InMemoryVaultService()
        await service.setFailure(.diskFull, for: .createVault)
        let model = await startedModel(service)
        guard case .setup(let setup) = model.phase else { throw WrongPhase() }
        setup.newPassword.password = password
        setup.newPassword.confirmation = password
        await setup.submit()
        #expect(setup.error == .diskFull)
        #expect(!setup.isWorking)
        await service.setFailure(nil, for: .createVault)
        await setup.submit()
        guard case .recoveryKey = model.phase else { throw WrongPhase() }
    }

    /// Setup must not be offered when the vault may exist but cannot be read.
    @Test func unknownStateDoesNotOfferSetup() async throws {
        let service = InMemoryVaultService(password: password)
        await service.setFailure(.storage(code: 5), for: .vaultExists)
        let model = await startedModel(service)
        guard case .failed(.storage(code: 5)) = model.phase else { throw WrongPhase() }
        await service.setFailure(nil, for: .vaultExists)
        await model.start()
        _ = try unlockModel(model)
    }

    @Test func wrongPasswordIsReportedAndCleared() async throws {
        let model = await startedModel(InMemoryVaultService(password: password))
        let unlock = try unlockModel(model)
        #expect(!unlock.canSubmit)
        unlock.password = "wrong"
        await unlock.submit()
        #expect(unlock.error == .wrongPassword)
        #expect(unlock.password.isEmpty)
        #expect(!isUnlocked(model))
    }

    @Test func recoveryKeySetsNewPassword() async throws {
        let service = InMemoryVaultService(password: password)
        let model = await startedModel(service)
        let recovery = try recoveryModel(model)
        recovery.keyText = try #require(await service.currentRecoveryKey()).text.lowercased()
        recovery.newPassword.password = "another long password"
        #expect(!recovery.canSubmit)
        recovery.newPassword.confirmation = "another long password"
        await recovery.submit()
        #expect(isUnlocked(model))
        #expect(recovery.keyText.isEmpty)
        await service.lock()
        try await service.unlock(password: "another long password")
    }

    @Test func badRecoveryKeyKeepsPassword() async throws {
        let service = InMemoryVaultService(password: password)
        let model = await startedModel(service)
        let recovery = try recoveryModel(model)
        recovery.newPassword.password = "another long password"
        recovery.newPassword.confirmation = "another long password"
        recovery.keyText = "ABCD"
        await recovery.submit()
        #expect(recovery.failure == .key(.incomplete))
        recovery.keyText = try #require(RecoveryKeyCode(rawBytes: Data(count: 32))).text
        await recovery.submit()
        #expect(recovery.failure == .vault(.wrongRecoveryKey))
        recovery.cancel()
        let unlock = try unlockModel(model)
        unlock.password = password
        await unlock.submit()
        #expect(isUnlocked(model))
    }

    @Test func leavingOldViewerKeepsNewOne() async throws {
        let service = InMemoryVaultService(password: password)
        let model = await startedModel(service)
        let unlock = try unlockModel(model)
        unlock.password = password
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { throw WrongPhase() }
        let file = try await service.addFile(named: "a.txt", content: Data("made up".utf8))
        await browser.reload()
        await browser.open(file.id)
        let old = try #require(model.viewer)
        await browser.open(file.id)
        let new = try #require(model.viewer)
        // Its view disappears only after the new one is open.
        old.leave()
        #expect(model.viewer === new)
        new.leave()
        #expect(model.viewer == nil)
    }

    @Test func lockClosesViewerAndBrowser() async throws {
        let service = InMemoryVaultService(password: password)
        let model = await startedModel(service)
        let unlock = try unlockModel(model)
        unlock.password = password
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { throw WrongPhase() }
        let file = try await service.addFile(named: "a.txt", content: Data("made up".utf8))
        await browser.reload()

        await browser.open(file.id)
        try #require(model.viewer).leave()
        #expect(model.viewer == nil)
        await browser.open(file.id)
        let viewer = try #require(model.viewer)
        await viewer.load()
        guard case .text("made up") = viewer.content else { throw WrongPhase() }

        browser.lock()
        #expect(model.viewer == nil && browser.items.isEmpty)
        guard case .closed = viewer.content else { throw WrongPhase() }
        // Waits for the lock the button has started.
        let again = try unlockModel(model)
        again.password = password
        await again.submit()
        #expect(isUnlocked(model))
        #expect(try await service.children(of: nil).count == 1)
    }

    @Test func newPasswordProblemsAppearOnlyWhenUseful() {
        var password = NewPassword()
        #expect(password.problem == .tooShort)
        #expect(password.visibleProblem == nil)
        password.password = "short"
        password.confirmation = "short"
        #expect(password.visibleProblem == .tooShort)
        password.password = "long enough password"
        password.confirmation = "long en"
        #expect(password.problem == .different)
        #expect(password.visibleProblem == nil)
        password.confirmation = "something else"
        #expect(password.visibleProblem == .different)
        password.confirmation = password.password
        #expect(password.problem == nil)
    }
}
