import Foundation
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Locking after inactivity together with the time in the background, as on iPhone and iPad.
@MainActor @Suite struct InactivityLockTests {
    private struct WrongPhase: Error {}

    private final class Clock {
        var now = ContinuousClock.now
    }

    @MainActor private struct Phone {
        let service: InMemoryVaultService
        let model: AppModel
        let background: BackgroundLock
        let autoLock: AutoLock
        let clock: Clock

        var isUnlocked: Bool {
            if case .unlocked = model.phase { true } else { false }
        }

        func unlock() async throws {
            guard case .locked(let unlock) = model.phase else { throw WrongPhase() }
            unlock.password = InactivityLockTests.password
            await unlock.submit()
            guard isUnlocked else { throw WrongPhase() }
        }
    }

    private static let password = "correct horse battery"

    /// An unlocked vault that nobody has touched since. The timers never end during a test.
    private func withPhone(delay: Int = 0, _ body: @MainActor (Phone) async throws -> Void) async throws {
        let name = "SealedSealTests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        let defaults = try #require(UserDefaults(suiteName: name))
        let service = InMemoryVaultService(password: Self.password)
        let model = AppModel(service: service)
        let clock = Clock()
        let background = BackgroundLock(
            model: model, defaults: defaults, minute: .seconds(60), now: { clock.now })
        background.minutes = delay
        let autoLock = AutoLock(
            defaults: defaults, minute: .seconds(60), now: { clock.now }, onExpire: { model.beginLocking() })
        model.autoLock = autoLock
        await model.start()
        let phone = Phone(
            service: service, model: model, background: background, autoLock: autoLock, clock: clock)
        try await phone.unlock()
        try await body(phone)
    }

    /// Unlocking with VoiceOver or biometrics needs no touch, so it must start the time itself.
    @Test func unlockingStartsTime() async throws {
        try await withPhone { phone in
            #expect(phone.autoLock.isWaiting)
            phone.clock.now += .seconds(299)
            #expect(!phone.autoLock.expireIfIdle())
            #expect(phone.isUnlocked)
            phone.clock.now += .seconds(1)
            #expect(phone.autoLock.expireIfIdle())
            #expect(!phone.isUnlocked)
            #expect(!phone.autoLock.isWaiting)
            try await phone.unlock()
            #expect(phone.autoLock.isWaiting)
        }
    }

    @Test func activityMovesLock() async throws {
        try await withPhone { phone in
            for _ in 0..<3 {
                phone.clock.now += .seconds(200)
                phone.model.autoLock?.registerActivity()
            }
            #expect(phone.isUnlocked)
            phone.clock.now += .seconds(300)
            #expect(phone.autoLock.expireIfIdle())
            #expect(!phone.isUnlocked)
        }
    }

    @Test func locksWithOpenFile() async throws {
        try await withPhone { phone in
            let entry = try await phone.service.addFile(named: "a.txt", content: Data("made up".utf8))
            guard case .unlocked(let browser) = phone.model.phase else { throw WrongPhase() }
            await browser.reload()
            await browser.open(entry.id)
            let viewer = try #require(phone.model.viewer)
            await viewer.load()
            phone.clock.now += .seconds(300)
            #expect(phone.autoLock.expireIfIdle())
            #expect(!phone.isUnlocked)
            #expect(phone.model.viewer == nil)
            guard case .closed = viewer.content else { throw WrongPhase() }
        }
    }

    @Test func locksWithOpenForm() async throws {
        try await withPhone { phone in
            phone.model.openSettings()
            phone.model.keys.startPasswordChange()
            guard case .passwordChange(let form) = phone.model.keys.screen else { throw WrongPhase() }
            form.currentPassword = Self.password
            phone.clock.now += .seconds(300)
            #expect(phone.autoLock.expireIfIdle())
            #expect(!phone.isUnlocked)
            #expect(!phone.model.isShowingSettings)
            if case .passwordChange = phone.model.keys.screen { Issue.record("The form is still open") }
        }
    }

    // MARK: Together with the background

    /// The look at the Control Center is not an activity and does not stop the time.
    @Test func timeRunsInInactiveScene() async throws {
        try await withPhone { phone in
            phone.clock.now += .seconds(200)
            phone.background.sceneChanged(to: .inactive)
            phone.background.sceneChanged(to: .active)
            phone.clock.now += .seconds(99)
            #expect(!phone.autoLock.expireIfIdle())
            phone.background.sceneChanged(to: .inactive)
            phone.clock.now += .seconds(1)
            #expect(phone.autoLock.expireIfIdle())
            #expect(!phone.isUnlocked)
            #expect(phone.model.isCovered)
        }
    }

    /// In the background only the delay counts; the return is an activity.
    @Test func backgroundHasOwnTime() async throws {
        try await withPhone(delay: 5) { phone in
            phone.autoLock.minutes = 1
            phone.clock.now += .seconds(50)
            phone.background.sceneChanged(to: .background)
            #expect(!phone.autoLock.isWaiting)
            phone.clock.now += .seconds(299)
            phone.background.sceneChanged(to: .inactive)
            #expect(!phone.autoLock.isWaiting)
            phone.background.sceneChanged(to: .active)
            #expect(phone.isUnlocked)
            #expect(phone.autoLock.isWaiting)
            phone.clock.now += .seconds(59)
            #expect(!phone.autoLock.expireIfIdle())
            phone.clock.now += .seconds(1)
            #expect(phone.autoLock.expireIfIdle())
            #expect(!phone.isUnlocked)
        }
    }

    /// The timer can be late; leaving the app must not give the vault more time.
    @Test func leavingAfterTimeLocks() async throws {
        try await withPhone(delay: 5) { phone in
            phone.clock.now += .seconds(300)
            phone.background.sceneChanged(to: .background)
            #expect(!phone.isUnlocked)
        }
    }
}
