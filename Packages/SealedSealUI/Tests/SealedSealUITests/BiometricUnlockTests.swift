import Foundation
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

#if os(macOS)
import SwiftUI
#endif

/// The locked screen and the settings with a made-up prompt.
@MainActor @Suite struct BiometricUnlockTests {
    private struct WrongScreen: Error {}

    private let password = "correct horse battery"
    private let sharing = SharingStub()
    private let service = InMemoryVaultService(password: "correct horse battery")

    /// Before the start, so that the first prompt can be prepared.
    private func newModel(_ key: BiometricStatus.Key = .on, isReady: Bool = true) async -> AppModel {
        await service.setBiometrics(BiometricStatus(method: .touchID, isReady: isReady, key: key))
        return AppModel(service: service, sharingSource: sharing)
    }

    private func unlockModel(_ model: AppModel) throws -> UnlockModel {
        guard case .locked(let unlock) = model.phase else { throw WrongScreen() }
        return unlock
    }

    private func isUnlocked(_ model: AppModel) -> Bool {
        if case .unlocked = model.phase { true } else { false }
    }

    private func wait(until isDone: () async -> Bool) async throws {
        for _ in 0..<1000 where await !isDone() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await isDone())
    }

    private func unlockWithPassword(_ model: AppModel) async throws {
        let unlock = try unlockModel(model)
        try await wait { !unlock.isWorking }
        unlock.password = password
        await unlock.submit()
        #expect(isUnlocked(model))
    }

    /// The app comes to the front; returns when a possible prompt is answered.
    private func comeBack(_ model: AppModel) async { await model.userDidReturn()?.value }

    // MARK: Asking by itself

    @Test func asksAfterStart() async throws {
        let model = await newModel()
        await model.start()
        try await wait { isUnlocked(model) }
        #expect(await service.promptCount == 1)
        _ = try await service.children(of: nil)
    }

    @Test func asksOnlyOnceAndThenOnButton() async throws {
        let model = await newModel()
        await service.setFailure(.biometricsCancelled, for: .biometrics)
        await model.start()
        let unlock = try unlockModel(model)
        try await wait { await service.promptCount == 1 && !unlock.isWorking }
        // A cancel is no error, and the end of the prompt brings the app to the front again.
        #expect(unlock.error == nil)
        model.isCovered = true
        model.isCovered = false
        await comeBack(model)
        #expect(await service.promptCount == 1)

        await service.setFailure(.biometricsNotRecognized, for: .biometrics)
        await unlock.unlockWithBiometrics()
        #expect(unlock.error == .biometricsNotRecognized)
        #expect(unlock.biometrics.canUnlock)
        await service.setFailure(nil, for: .biometrics)
        await unlock.unlockWithBiometrics()
        #expect(await service.promptCount == 3)
        #expect(isUnlocked(model))
    }

    @Test func doesNotAskAfterLockByHand() async throws {
        let model = await newModel()
        await model.start()
        try await wait { isUnlocked(model) }
        guard case .unlocked(let browser) = model.phase else { throw WrongScreen() }
        browser.lock()
        await comeBack(model)
        model.isCovered = true
        model.isCovered = false
        await comeBack(model)
        #expect(await service.promptCount == 1)
        let unlock = try unlockModel(model)
        try await wait { unlock.biometrics.canUnlock }
        await unlock.unlockWithBiometrics()
        #expect(isUnlocked(model))
    }

    /// Going to the background and the timer of the Mac lock also a vault that is already locked.
    @Test(arguments: [true, false]) func repeatedLockDoesNotAllowAnotherPrompt(isLockedByHand: Bool) async throws {
        let model = await newModel()
        if !isLockedByHand { await service.setFailure(.biometricsCancelled, for: .biometrics) }
        await model.start()
        if isLockedByHand {
            try await wait { isUnlocked(model) }
            guard case .unlocked(let browser) = model.phase else { throw WrongScreen() }
            browser.lock()
        } else {
            let unlock = try unlockModel(model)
            try await wait { await service.promptCount == 1 && !unlock.isWorking }
        }
        model.isCovered = true
        await model.lock()
        model.isCovered = false
        await comeBack(model)
        #expect(await service.promptCount == 1)
        #expect(!isUnlocked(model))
        // A new unlocking starts from the beginning.
        await service.setFailure(nil, for: .biometrics)
        try await unlockWithPassword(model)
        await model.lock()
        await comeBack(model)
        #expect(await service.promptCount == 2)
        #expect(isUnlocked(model))
    }

    /// Nobody may be there when the time is over, so the prompt waits for the user.
    @Test func asksAfterAutomaticLockWhenUserReturns() async throws {
        let model = await newModel()
        await model.start()
        try await wait { isUnlocked(model) }
        await model.lock()
        let unlock = try unlockModel(model)
        try await wait { unlock.biometrics.canUnlock }
        #expect(await service.promptCount == 1)
        model.isCovered = true
        await comeBack(model)
        #expect(await service.promptCount == 1)
        model.isCovered = false
        try await wait { isUnlocked(model) }
        #expect(await service.promptCount == 2)
    }

    private final class Clock { var now = ContinuousClock.now }

    /// iPhone and iPad follow the same rules as the Mac: the prompt waits for a sign of the user and comes only once.
    @Test func asksAfterInactivityWithFirstActivity() async throws {
        let name = "SealedSealTests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let defaults = try #require(UserDefaults(suiteName: name))
        let model = await newModel()
        let clock = Clock()
        let background = BackgroundLock(model: model, defaults: defaults, minute: .seconds(60), now: { clock.now })
        let autoLock = AutoLock(
            defaults: defaults, minute: .seconds(60), now: { clock.now }, onExpire: { model.beginLocking() })
        model.autoLock = autoLock
        await model.start()
        try await wait { isUnlocked(model) }

        // The time is over, nobody is there.
        clock.now += .seconds(300)
        #expect(autoLock.expireIfIdle())
        try await wait { (try? unlockModel(model).biometrics.canUnlock) == true }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await service.promptCount == 1)
        model.registerActivity()
        try await wait { isUnlocked(model) }
        #expect(await service.promptCount == 2)

        // After a cancel neither another touch nor the return from the Control Center asks again.
        await service.setFailure(.biometricsCancelled, for: .biometrics)
        clock.now += .seconds(300)
        #expect(autoLock.expireIfIdle())
        let unlock = try unlockModel(model)
        model.registerActivity()
        try await wait { await service.promptCount == 3 && !unlock.isWorking }
        model.registerActivity()
        background.sceneChanged(to: .inactive)
        background.sceneChanged(to: .active)
        await comeBack(model)
        #expect(await service.promptCount == 3)

        // Nor after the Lock button, also when the time is over later.
        await service.setFailure(nil, for: .biometrics)
        try await unlockWithPassword(model)
        guard case .unlocked(let browser) = model.phase else { throw WrongScreen() }
        browser.lock()
        model.registerActivity()
        clock.now += .seconds(300)
        #expect(autoLock.expireIfIdle())
        model.registerActivity()
        await comeBack(model)
        #expect(await service.promptCount == 3)
        #expect(!isUnlocked(model))
    }

    @Test(arguments: [BiometricStatus.Key.off, .on]) func nothingIsOfferedWhenNotPossible(
        _ key: BiometricStatus.Key
    ) async throws {
        let model = await newModel(key, isReady: key == .off)
        await model.start()
        await comeBack(model)
        #expect(try !unlockModel(model).biometrics.canUnlock)
        #expect(await service.promptCount == 0)
        try await unlockWithPassword(model)
    }

    // MARK: During the prompt

    @Test func lockEndsPrompt() async throws {
        let model = await newModel()
        await service.holdPrompts()
        await model.start()
        try await wait { await service.promptCount == 1 }
        let unlock = try unlockModel(model)
        await model.lock()
        // The prompt is closed, otherwise this would never end.
        try await wait { !unlock.isWorking }
        #expect(!isUnlocked(model))
        await #expect(throws: VaultError.locked) { try await service.children(of: nil) }
        await service.answerPrompts()
        await comeBack(model)
        #expect(await service.promptCount == 1)
        try await unlockWithPassword(model)
    }

    @Test(arguments: [true, false]) func sharingDuringPromptKeepsVaultLocked(isNoticed: Bool) async throws {
        let model = await newModel()
        await service.holdPrompts()
        await model.start()
        try await wait { await service.promptCount == 1 }
        let unlock = try unlockModel(model)
        sharing.set(screen: .shared(target: nil), isNoticed: isNoticed)
        if !isNoticed { await service.answerPrompts() }
        try await wait { !unlock.isWorking }
        #expect(!isUnlocked(model))
        #expect(model.sharing.isSharing)
        // Without a notice the vault was open for a moment, but nothing of it was shown.
        try await wait { await (try? service.children(of: nil)) == nil }
    }

    @Test(arguments: [true, false]) func neverAsksWhileSharing(isNoticed: Bool) async throws {
        let model = await newModel()
        sharing.set(audio: .shared(target: nil), isNoticed: false)
        if !isNoticed { sharing.set(isNoticed: true) }
        await model.start()
        if !isNoticed { try await wait { isUnlocked(model) } }
        let count = isNoticed ? 0 : 1
        if !isNoticed {
            await model.lock()
            sharing.set(audio: .shared(target: nil), isNoticed: false)
        }
        await comeBack(model)
        try await wait { (try? unlockModel(model).biometrics.canUnlock) == true }
        await (try unlockModel(model)).unlockWithBiometrics()
        #expect(await service.promptCount == count)
        #expect(!isUnlocked(model))
    }

    // MARK: Lost key

    @Test func lossIsExplainedAndPasswordStillWorks() async throws {
        let model = await newModel()
        await service.setFailure(.biometricKeyLost(.enrollmentChanged), for: .biometrics)
        await model.start()
        let unlock = try unlockModel(model)
        try await wait { unlock.biometrics.key == .lost(.enrollmentChanged) }
        #expect(!unlock.biometrics.canUnlock)
        try await unlockWithPassword(model)
        await model.keys.refreshBiometrics()
        #expect(model.keys.biometrics.key == .off)
    }

    // MARK: Settings

    private func openSettings(_ key: BiometricStatus.Key) async throws -> KeySettingsModel {
        let model = await newModel(key, isReady: true)
        await model.start()
        if key == .off { try await unlockWithPassword(model) } else { try await wait { isUnlocked(model) } }
        await model.keys.refreshBiometrics()
        #expect(model.keys.biometrics.key == key)
        return model.keys
    }

    private func request(_ keys: KeySettingsModel) throws -> BiometricRequestModel {
        guard case .biometricRequest(let form) = keys.screen else { throw WrongScreen() }
        return form
    }

    @Test func switchAsksForPassword() async throws {
        let keys = try await openSettings(.off)
        keys.setBiometrics(true)
        let form = try request(keys)
        #expect(!form.canSubmit)
        form.password = "wrong"
        await form.submit()
        #expect(form.error == .wrongPassword && form.password.isEmpty)
        #expect(await service.biometricStatus().key == .off)

        form.password = password
        await form.submit()
        try await wait { keys.biometrics.key == .on }
        #expect(form.password.isEmpty)
        guard case .overview = keys.screen else { throw WrongScreen() }
    }

    @Test func leavingFormTurnsNothingOn() async throws {
        let keys = try await openSettings(.off)
        keys.setBiometrics(true)
        keys.cancel()
        guard case .overview = keys.screen else { throw WrongScreen() }
        keys.setBiometrics(true)
        keys.vaultDidLock()
        guard case .overview = keys.screen else { throw WrongScreen() }
        #expect(keys.setBiometrics(true) == nil)
        #expect(await service.biometricStatus().key == .off)
    }

    @Test func turningOffNeedsNoPasswordAndReportsFailure() async throws {
        let keys = try await openSettings(.on)
        await service.setFailure(.storage(code: 5), for: .changeKeys)
        await keys.setBiometrics(false)?.value
        #expect(keys.biometricsError == .storage(code: 5))
        #expect(keys.biometrics.key == .on)
        await service.setFailure(nil, for: .changeKeys)
        await keys.setBiometrics(false)?.value
        #expect(keys.biometricsError == nil)
        #expect(keys.biometrics.key == .off)
    }

    // MARK: Pictures

    #if os(macOS)
    @Test(.enabled(if: OffscreenRenderer.directory != nil)) func pictures() async throws {
        let model = await newModel()
        await service.setFailure(.biometricsCancelled, for: .biometrics)
        await model.start()
        try await wait { await service.promptCount == 1 }
        let size = CGSize(width: 700, height: 560)
        try await OffscreenRenderer.render(RootView(model: model), named: "biometrics-1-locked", size: size)
        await service.setFailure(.biometricKeyLost(.enrollmentChanged), for: .biometrics)
        await (try unlockModel(model)).unlockWithBiometrics()
        try await OffscreenRenderer.render(RootView(model: model), named: "biometrics-2-lost", size: size)
        try await unlockWithPassword(model)
        await model.keys.refreshBiometrics()
        let name = "SealedSealTests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let autoLock = AutoLock(defaults: try #require(UserDefaults(suiteName: name))) {}
        let settings = SettingsView(model: model, autoLock: autoLock)
        try await OffscreenRenderer.render(settings, named: "biometrics-3-settings", size: size)
        model.keys.setBiometrics(true)
        try await OffscreenRenderer.render(settings, named: "biometrics-4-password", size: size)
    }
    #endif
}
