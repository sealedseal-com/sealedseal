import Foundation
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

@MainActor @Suite struct KeySettingsTests {
    private struct WrongScreen: Error {}

    private let password = "correct horse battery"
    private let newPassword = "another long password"

    private func unlock(_ model: AppModel, _ password: String) async throws {
        guard case .locked(let unlock) = model.phase else { throw WrongScreen() }
        unlock.password = password
        await unlock.submit()
        guard case .unlocked = model.phase else { throw WrongScreen() }
    }

    private func unlockedModel(_ service: any VaultService) async throws -> AppModel {
        let model = AppModel(service: service)
        await model.start()
        try await unlock(model, password)
        return model
    }

    private func passwordForm(_ keys: KeySettingsModel) throws -> PasswordChangeModel {
        keys.startPasswordChange()
        guard case .passwordChange(let form) = keys.screen else { throw WrongScreen() }
        form.currentPassword = password
        form.newPassword.password = newPassword
        form.newPassword.confirmation = newPassword
        return form
    }

    private func recoveryKeyForm(_ keys: KeySettingsModel) throws -> RecoveryKeyRequestModel {
        keys.startRecoveryKeyRequest()
        guard case .recoveryKeyRequest(let form) = keys.screen else { throw WrongScreen() }
        form.password = password
        return form
    }

    private func isOverview(_ keys: KeySettingsModel) -> Bool {
        if case .overview = keys.screen { true } else { false }
    }

    @Test func passwordChanges() async throws {
        let service = InMemoryVaultService(password: password)
        let model = try await unlockedModel(service)
        let form = try passwordForm(model.keys)

        form.newPassword.confirmation = "different"
        #expect(!form.canSubmit)
        form.newPassword.confirmation = newPassword
        form.currentPassword = "wrong"
        await form.submit()
        #expect(form.error == .wrongPassword)
        #expect(form.currentPassword.isEmpty)
        #expect(!isOverview(model.keys) && !model.keys.isPasswordChanged)

        form.currentPassword = password
        await form.submit()
        #expect(isOverview(model.keys) && model.keys.isPasswordChanged)
        #expect(form.newPassword == NewPassword())
        await model.lock()
        #expect(!model.keys.isPasswordChanged)
        await #expect(throws: VaultError.wrongPassword) { try await service.unlock(password: password) }
        try await unlock(model, newPassword)
    }

    @Test func failureKeepsOldKeys() async throws {
        let service = InMemoryVaultService(password: password)
        let oldKey = await service.currentRecoveryKey()
        let model = try await unlockedModel(service)
        await service.setFailure(.diskFull, for: .changeKeys)
        let form = try passwordForm(model.keys)
        await form.submit()
        #expect(form.error == .diskFull)
        model.keys.cancel()
        let request = try recoveryKeyForm(model.keys)
        await request.submit()
        #expect(request.error == .diskFull)
        #expect(!model.keys.isPasswordChanged)
        #expect(await service.currentRecoveryKey() == oldKey)
        await model.lock()
        try await unlock(model, password)
    }

    @Test func newRecoveryKeyIsShownUntilConfirmed() async throws {
        let service = InMemoryVaultService(password: password)
        let oldKey = try #require(await service.currentRecoveryKey())
        let model = try await unlockedModel(service)
        let form = try recoveryKeyForm(model.keys)
        form.password = "wrong"
        await form.submit()
        #expect(form.error == .wrongPassword)
        #expect(await service.currentRecoveryKey() == oldKey)
        form.password = password
        await form.submit()

        // Neither a lock nor closing the window may lose the only copy.
        await model.lock()
        model.keys.cancel()
        guard case .recoveryKey(let shown) = model.keys.screen else { throw WrongScreen() }
        #expect(shown.key != oldKey)
        #expect(await service.currentRecoveryKey() == shown.key)
        shown.confirm()
        #expect(!isOverview(model.keys))
        shown.isWrittenDown = true
        shown.confirm()
        #expect(isOverview(model.keys))

        await #expect(throws: VaultError.wrongRecoveryKey) {
            try await service.unlock(recoveryKey: oldKey, newPassword: newPassword)
        }
        try await service.unlock(recoveryKey: shown.key, newPassword: newPassword)
    }

    @Test func lockDropsFormsAndTypedSecrets() async throws {
        let model = try await unlockedModel(InMemoryVaultService(password: password))
        _ = try passwordForm(model.keys)
        await model.lock()
        #expect(isOverview(model.keys) && !model.keys.isUnlocked)
        model.keys.startPasswordChange()
        model.keys.startRecoveryKeyRequest()
        #expect(isOverview(model.keys))
        try await unlock(model, password)
        #expect(model.keys.isUnlocked)
        _ = try recoveryKeyForm(model.keys)
        model.keys.cancel()
        #expect(isOverview(model.keys))
    }

    /// The change is already stored when the lock comes, so the user must get the key.
    @Test func keyCreatedDuringLockIsShown() async throws {
        let service = SlowVaultService(InMemoryVaultService(password: password))
        await service.finish()
        let model = try await unlockedModel(service)
        await service.reset()
        let form = try recoveryKeyForm(model.keys)
        let submitting = Task { await form.submit() }
        await service.waitUntilStarted()
        model.keys.cancel()
        #expect(!isOverview(model.keys))
        await model.lock()
        #expect(isOverview(model.keys))
        await service.finish()
        await submitting.value
        guard case .recoveryKey(let shown) = model.keys.screen else { throw WrongScreen() }
        #expect(await service.vault.currentRecoveryKey() == shown.key)
    }

    /// The window can be closed while the change is running. The typed passwords must not wait there for its next opening.
    @Test(arguments: [false, true])
    func closingWindowDropsRunningPasswordForm(isRefused: Bool) async throws {
        let service = SlowVaultService(InMemoryVaultService(password: password))
        await service.finish()
        let model = try await unlockedModel(service)
        await service.reset()
        if isRefused { await service.vault.setFailure(.diskFull, for: .changeKeys) }
        let form = try passwordForm(model.keys)
        let submitting = Task { await form.submit() }
        await service.waitUntilStarted()
        model.keys.cancel()
        #expect(isOverview(model.keys))
        await service.finish()
        await submitting.value
        #expect(isOverview(model.keys))
        #expect(model.keys.isPasswordChanged == !isRefused)
        await model.lock()
        try await unlock(model, isRefused ? password : newPassword)
    }

    @Test func finishedChangeKeepsNewerForm() async throws {
        let service = SlowVaultService(InMemoryVaultService(password: password))
        await service.finish()
        let model = try await unlockedModel(service)
        await service.reset()
        let first = try passwordForm(model.keys)
        let submitting = Task { await first.submit() }
        await service.waitUntilStarted()
        model.keys.cancel()
        let second = try passwordForm(model.keys)
        await service.finish()
        await submitting.value
        guard case .passwordChange(let shown) = model.keys.screen else { throw WrongScreen() }
        #expect(shown === second)
        #expect(second.newPassword.password == newPassword)
        model.keys.cancel()
        #expect(isOverview(model.keys) && model.keys.isPasswordChanged)
    }

    @Test func passwordChangeRefusedByLockIsNotReported() async throws {
        let service = SlowVaultService(InMemoryVaultService(password: password))
        await service.finish()
        let model = try await unlockedModel(service)
        await service.reset()
        let form = try passwordForm(model.keys)
        let submitting = Task { await form.submit() }
        await service.waitUntilStarted()
        await model.lock()
        await service.finish()
        await submitting.value
        #expect(!model.keys.isPasswordChanged)
        try await unlock(model, password)
    }

    @Test func damagedRecoveryPartIsOffered() async throws {
        let service = InMemoryVaultService(password: password)
        let intact = try await unlockedModel(service)
        await intact.keys.checkRecoveryKey()
        #expect(!intact.keys.isRecoveryKeyDamaged)
        await intact.lock()

        await service.damageRecoveryPart()
        let model = try await unlockedModel(service)
        await model.keys.checkRecoveryKey()
        #expect(model.keys.isRecoveryKeyDamaged)
        await model.lock()
        #expect(!model.keys.isRecoveryKeyDamaged)
        try await unlock(model, password)
        await model.keys.checkRecoveryKey()
        let form = try recoveryKeyForm(model.keys)
        await form.submit()
        #expect(!model.keys.isRecoveryKeyDamaged)
        #expect(try await !service.needsNewRecoveryKey())
    }

    /// The app may end before the user has saved the new key.
    @Test func unseenRecoveryKeyIsOffered() async throws {
        let service = InMemoryVaultService(password: password)
        await service.forgetConfirmation()
        let model = try await unlockedModel(service)
        await model.keys.checkRecoveryKey()
        #expect(model.keys.isRecoveryKeyDamaged)
        let form = try recoveryKeyForm(model.keys)
        await form.submit()
        #expect(try await service.needsNewRecoveryKey())
        guard case .recoveryKey(let shown) = model.keys.screen else {
            Issue.record("The key is not shown.")
            return
        }
        shown.isWrittenDown = true
        shown.confirm()
        #expect(isOverview(model.keys))
        while try await service.needsNewRecoveryKey() { await Task.yield() }
        #expect(!model.keys.isRecoveryKeyDamaged)
    }

    // MARK: Screen of iPhone and iPad

    @Test func settingsOpenOnlyInUnlockedVault() async throws {
        let model = AppModel(service: InMemoryVaultService(password: password))
        await model.start()
        model.openSettings()
        #expect(!model.isShowingSettings)
        try await unlock(model, password)
        model.openSettings()
        #expect(model.isShowingSettings)
        let form = try passwordForm(model.keys)
        await form.submit()
        #expect(model.isShowingSettings && isOverview(model.keys))
        _ = try passwordForm(model.keys)
        model.closeSettings()
        #expect(!model.isShowingSettings && isOverview(model.keys))
    }

    @Test func lockClosesSettings() async throws {
        let model = try await unlockedModel(InMemoryVaultService(password: password))
        model.openSettings()
        _ = try passwordForm(model.keys)
        await model.lock()
        #expect(!model.isShowingSettings && isOverview(model.keys))
        // The next unlocking starts in the main window.
        try await unlock(model, password)
        #expect(!model.isShowingSettings)
    }

    /// Leaving the app while the key is being created or before it is written down must not lose it.
    @Test func newRecoveryKeySurvivesBackground() async throws {
        let name = "SealedSealTests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let service = InMemoryVaultService(password: password)
        let model = try await unlockedModel(service)
        let lock = BackgroundLock(model: model, defaults: try #require(UserDefaults(suiteName: name)))
        model.openSettings()
        let form = try recoveryKeyForm(model.keys)
        await form.submit()
        await lock.sceneChanged(to: .background)?.value
        lock.sceneChanged(to: .active)
        guard case .locked = model.phase, case .recoveryKey(let shown) = model.keys.screen else { throw WrongScreen() }
        #expect(await service.currentRecoveryKey() == shown.key)
        shown.isWrittenDown = true
        shown.confirm()
        #expect(isOverview(model.keys) && !model.isShowingSettings)
    }
}

#if os(macOS)
/// Images of the settings for a visual check; see `OffscreenRenderer`.
@MainActor @Suite(.enabled(if: OffscreenRenderer.directory != nil))
struct SettingsRenderings {
    @Test func settings() async throws {
        let password = "made up password"
        let service = InMemoryVaultService(password: password)
        await service.damageRecoveryPart()
        let model = AppModel(service: service)
        await model.start()
        let name = "SealedSealTests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let defaults = try #require(UserDefaults(suiteName: name))
        let view = SettingsView(model: model, autoLock: AutoLock(defaults: defaults, onExpire: {}))
        func render(_ name: String) async throws {
            try await OffscreenRenderer.render(view, named: name, size: CGSize(width: 460, height: 640))
        }

        try await render("settings-1-locked")
        guard case .locked(let unlock) = model.phase else { return }
        unlock.password = password
        await unlock.submit()
        await model.keys.checkRecoveryKey()
        try await render("settings-2-damaged")
        try await OffscreenRenderer.render(RootView(model: model), named: "settings-3-banner")

        model.keys.startPasswordChange()
        guard case .passwordChange(let form) = model.keys.screen else { return }
        form.currentPassword = "wrong"
        form.newPassword.password = "another password"
        form.newPassword.confirmation = "another password"
        await form.submit()
        try await render("settings-4-password")
        form.currentPassword = password
        await form.submit()
        try await render("settings-5-changed")

        model.keys.startRecoveryKeyRequest()
        try await render("settings-6-request")
        guard case .recoveryKeyRequest(let request) = model.keys.screen else { return }
        request.password = "another password"
        await request.submit()
        try await render("settings-7-key")
    }
}
#endif
