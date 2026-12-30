import Foundation
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Locking on iPhone and iPad after the app goes to the background.
@MainActor @Suite struct BackgroundLockTests {
    private struct WrongPhase: Error {}

    /// The clock of the lock. It runs also while the device sleeps and does not know the system time.
    private final class Clock {
        var now = ContinuousClock.now
    }

    private struct Phone {
        let service: InMemoryVaultService
        let model: AppModel
        let lock: BackgroundLock
        let clock: Clock

        @MainActor var isUnlocked: Bool {
            if case .unlocked = model.phase { true } else { false }
        }
    }

    private static let password = "correct horse battery"

    private func withDefaults(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        let name = "SealedSealTests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: name) }
        try await body(try #require(UserDefaults(suiteName: name)))
    }

    /// An unlocked vault. By default the timer never ends during a test, as when the system suspends the app.
    private func withPhone(
        minutes: Int, minute: Duration = .seconds(60), _ body: @MainActor (Phone) async throws -> Void
    ) async throws {
        try await withDefaults { defaults in
            let service = InMemoryVaultService(password: Self.password, chunkSize: 1 << 20)
            let model = AppModel(service: service)
            let clock = Clock()
            let lock = BackgroundLock(model: model, defaults: defaults, minute: minute, now: { clock.now })
            lock.minutes = minutes
            await model.start()
            let phone = Phone(service: service, model: model, lock: lock, clock: clock)
            try await unlock(phone)
            try await body(phone)
        }
    }

    private func unlock(_ phone: Phone) async throws {
        guard case .locked(let unlock) = phone.model.phase else { throw WrongPhase() }
        unlock.password = Self.password
        await unlock.submit()
        try #require(phone.isUnlocked)
    }

    // MARK: Without a delay

    @Test func inactiveSceneIsOnlyCovered() async throws {
        try await withPhone(minutes: 0) { phone in
            #expect(phone.lock.sceneChanged(to: .inactive) == nil)
            #expect(phone.model.isCovered)
            #expect(phone.isUnlocked)
            phone.clock.now += .seconds(3600)
            #expect(phone.lock.sceneChanged(to: .active) == nil)
            #expect(!phone.model.isCovered)
            #expect(phone.isUnlocked)
        }
    }

    @Test func sceneInBackgroundLocksAndStaysCovered() async throws {
        try await withPhone(minutes: 0) { phone in
            phone.lock.sceneChanged(to: .inactive)
            let locking = try #require(phone.lock.sceneChanged(to: .background))
            // At once, because the system takes the picture for the app switcher right after that.
            #expect(!phone.isUnlocked)
            #expect(phone.model.isCovered)
            await locking.value
            await #expect(throws: VaultError.locked) { try await phone.service.children(of: nil) }
            // On the way back the scene is first inactive.
            phone.lock.sceneChanged(to: .inactive)
            #expect(phone.model.isCovered)
            phone.lock.sceneChanged(to: .active)
            #expect(!phone.model.isCovered)
            #expect(!phone.isUnlocked)
        }
    }

    // MARK: With a delay

    @Test func returnBeforeDelayKeepsVaultOpen() async throws {
        try await withPhone(minutes: 2) { phone in
            for _ in 0..<2 {
                phone.lock.sceneChanged(to: .inactive)
                let waiting = try #require(phone.lock.sceneChanged(to: .background))
                #expect(phone.model.isCovered)
                #expect(phone.isUnlocked)
                phone.clock.now += .seconds(119)
                #expect(phone.lock.sceneChanged(to: .inactive) == nil)
                #expect(phone.model.isCovered)
                #expect(phone.lock.sceneChanged(to: .active) == nil)
                #expect(!phone.model.isCovered)
                #expect(phone.isUnlocked)
                // The timer ends without locking; the next stay in the background counts from the beginning.
                await waiting.value
                #expect(phone.isUnlocked)
            }
            _ = try await phone.service.children(of: nil)
        }
    }

    /// The timer did not run, because the app was suspended. The vault must be locked while the cover is still shown.
    @Test(arguments: [Duration.seconds(120), .seconds(30 * 24 * 3600)])
    func returnAfterDelayLocksUnderCover(time: Duration) async throws {
        try await withPhone(minutes: 2) { phone in
            phone.lock.sceneChanged(to: .background)
            #expect(phone.isUnlocked)
            phone.clock.now += time
            let locking = try #require(phone.lock.sceneChanged(to: .inactive))
            #expect(!phone.isUnlocked)
            #expect(phone.model.isCovered)
            await locking.value
            await #expect(throws: VaultError.locked) { try await phone.service.children(of: nil) }
            phone.lock.sceneChanged(to: .active)
            #expect(!phone.model.isCovered)
            // The old stay in the background does not lock the vault again.
            try await unlock(phone)
            phone.lock.sceneChanged(to: .inactive)
            phone.lock.sceneChanged(to: .active)
            #expect(phone.isUnlocked)
        }
    }

    /// The scene may become active without the step between.
    @Test func returnStraightToActiveLocksToo() async throws {
        try await withPhone(minutes: 1) { phone in
            phone.lock.sceneChanged(to: .background)
            phone.clock.now += .seconds(60)
            #expect(phone.lock.sceneChanged(to: .active) != nil)
            #expect(!phone.isUnlocked)
        }
    }

    /// Only an active scene is a return. Otherwise a look into the app switcher would start the delay again.
    @Test func delayGoesOnUntilSceneIsActive() async throws {
        try await withPhone(minutes: 2) { phone in
            phone.lock.sceneChanged(to: .background)
            phone.clock.now += .seconds(70)
            phone.lock.sceneChanged(to: .inactive)
            phone.lock.sceneChanged(to: .background)
            phone.clock.now += .seconds(50)
            phone.lock.sceneChanged(to: .inactive)
            #expect(!phone.isUnlocked)
        }
    }

    /// While the system lets the app run, it does not wait for the return.
    @Test(.timeLimit(.minutes(1))) func timerLocksInBackground() async throws {
        try await withDefaults { defaults in
            let service = InMemoryVaultService(password: Self.password)
            let model = AppModel(service: service)
            let lock = BackgroundLock(model: model, defaults: defaults, minute: .milliseconds(20), now: { .now })
            lock.minutes = 1
            await model.start()
            try await unlock(Phone(service: service, model: model, lock: lock, clock: Clock()))
            await lock.sceneChanged(to: .background)?.value
            // The task ends only when the keys are wiped, because the app may be suspended then.
            await #expect(throws: VaultError.locked) { try await service.children(of: nil) }
            #expect(model.isCovered)
        }
    }

    /// The default clock must run during sleep and must not follow the system time.
    @Test func clockIsIndependentOfSystemTime() async throws {
        try await withDefaults { defaults in
            let model = AppModel(service: InMemoryVaultService(password: Self.password))
            let clock: ContinuousClock.Instant = BackgroundLock(model: model, defaults: defaults).now()
            #expect(clock.duration(to: .now) < .seconds(60))
        }
    }

    @Test func lockedDeviceLocksVaultAtOnce() async throws {
        try await withPhone(minutes: 5) { phone in
            let waiting = try #require(phone.lock.sceneChanged(to: .background))
            #expect(phone.isUnlocked)
            await phone.lock.deviceDidLock().value
            #expect(!phone.isUnlocked)
            await waiting.value
            await #expect(throws: VaultError.locked) { try await phone.service.children(of: nil) }
        }
    }

    @Test func videoStopsInBackground() async throws {
        try await withPhone(minutes: 5) { phone in
            let video = try await VideoViewerTests.video.value
            let entry = try await phone.service.addFile(named: "a.mov", content: video)
            guard case .unlocked(let browser) = phone.model.phase else { throw WrongPhase() }
            await browser.reload()
            await browser.open(entry.id)
            let viewer = try #require(phone.model.viewer)
            await viewer.load()
            guard case .video(let player) = viewer.content else { throw WrongPhase() }
            for _ in 0..<1000 where !player.isReady { try await Task.sleep(for: .milliseconds(10)) }
            player.volume = 0
            player.togglePlayback()
            #expect(player.player.rate != 0)
            phone.lock.sceneChanged(to: .background)
            #expect(player.player.rate == 0)
            #expect(player.isReady)
            await phone.model.lock()
        }
    }

    @Test func delayIsStoredOnDevice() async throws {
        try await withDefaults { defaults in
            let model = AppModel(service: InMemoryVaultService(password: Self.password))
            let lock = BackgroundLock(model: model, defaults: defaults)
            #expect(lock.minutes == 0)
            lock.minutes = 2
            #expect(BackgroundLock(model: model, defaults: defaults).minutes == 2)
            #expect(BackgroundLock.choices == [0, 1, 2, 5])
            // Older versions offered up to 60 minutes. An unknown value must not mean a longer delay.
            for (value, minutes) in [(60, 5), (15, 5), (10, 5), (100_000, 5), (5, 5), (3, 0), (-1, 0)] {
                defaults.set(value, forKey: "backgroundLockMinutes")
                #expect(BackgroundLock(model: model, defaults: defaults).minutes == minutes)
            }
        }
    }
}
