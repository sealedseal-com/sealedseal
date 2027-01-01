import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

#if os(macOS)
import AppKit
#endif

@MainActor @Suite struct LockTests {
    private struct WrongPhase: Error {}

    private let password = "correct horse battery"

    private func unlockModel(_ model: AppModel) throws -> UnlockModel {
        guard case .locked(let unlock) = model.phase else { throw WrongPhase() }
        return unlock
    }

    private func isUnlocked(_ model: AppModel) -> Bool {
        if case .unlocked = model.phase { true } else { false }
    }

    private func unlockedModel(_ service: any VaultService) async throws -> AppModel {
        let model = AppModel(service: service)
        await model.start()
        let unlock = try unlockModel(model)
        unlock.password = password
        await unlock.submit()
        #expect(isUnlocked(model))
        return model
    }

    // MARK: AppModel

    @Test func contentDisappearsBeforeKeysAreWiped() async throws {
        let service = InMemoryVaultService(password: password)
        let model = try await unlockedModel(service)
        let locking = model.beginLocking()
        #expect(!isUnlocked(model))
        await locking.value
        await #expect(throws: VaultError.locked) { try await service.children(of: nil) }
    }

    @Test func lockDropsTypedSecrets() async throws {
        let model = AppModel(service: InMemoryVaultService(password: password))
        await model.start()
        try unlockModel(model).password = "half typed"
        await model.lock()
        #expect(try unlockModel(model).password.isEmpty)
        try unlockModel(model).forgotPassword()
        await model.lock()
        _ = try unlockModel(model)
    }

    @Test func lockDropsTypedNewPassword() async throws {
        let model = AppModel(service: InMemoryVaultService())
        await model.start()
        guard case .setup(let setup) = model.phase else { throw WrongPhase() }
        setup.newPassword.password = password
        setup.newPassword.confirmation = password
        await model.lock()
        #expect(setup.newPassword == NewPassword())
        #expect(!setup.canSubmit)
    }

    enum Opening: CaseIterable, Sendable {
        case creation, password, recoveryKey
    }

    /// Otherwise the late lock would close the vault while the app shows it as unlocked.
    @Test(arguments: Opening.allCases) func openingWaitsForPendingLocks(_ opening: Opening) async throws {
        let vault = InMemoryVaultService(password: opening == .creation ? nil : password)
        let service = SlowVaultService(vault)
        await service.finish()
        let model = AppModel(service: service)
        await model.start()
        await service.holdLocks()
        model.beginLocking()
        model.beginLocking()
        let submitting = try await submit(opening, to: model, vault: vault)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await !service.hasStarted)
        await service.releaseLocks()
        await submitting.value
        if case .recoveryKey(let recoveryKey) = model.phase {
            recoveryKey.isWrittenDown = true
            recoveryKey.confirm()
        }
        #expect(isUnlocked(model))
        #expect(service.finishedLocks.value == 2)
        _ = try await vault.children(of: nil)
    }

    /// A lock after the submission wins, whether the opening has started or still waits for an earlier lock.
    @Test(arguments: Opening.allCases, [true, false])
    func lockAfterSubmissionWins(_ opening: Opening, isWaiting: Bool) async throws {
        let vault = InMemoryVaultService(password: opening == .creation ? nil : password)
        let service = SlowVaultService(vault)
        let model = AppModel(service: service)
        await model.start()
        if isWaiting {
            await service.holdLocks()
            model.beginLocking()
        }
        let submitting = try await submit(opening, to: model, vault: vault)
        if isWaiting { try await Task.sleep(for: .milliseconds(50)) } else { await service.waitUntilStarted() }
        let locking = model.beginLocking()
        await service.releaseLocks()
        await locking.value
        await service.finish()
        await submitting.value
        #expect(!isUnlocked(model))
        await #expect(throws: VaultError.locked) { try await vault.children(of: nil) }
    }

    private func submit(
        _ opening: Opening, to model: AppModel, vault: InMemoryVaultService
    ) async throws -> Task<Void, Never> {
        switch opening {
        case .creation:
            guard case .setup(let setup) = model.phase else { throw WrongPhase() }
            setup.newPassword.password = password
            setup.newPassword.confirmation = password
            return Task { await setup.submit() }
        case .password:
            let unlock = try unlockModel(model)
            unlock.password = password
            return Task { await unlock.submit() }
        case .recoveryKey:
            let key = try #require(await vault.currentRecoveryKey())
            try unlockModel(model).forgotPassword()
            guard case .recovery(let recovery) = model.phase else { throw WrongPhase() }
            recovery.keyText = key.text
            recovery.newPassword.password = password
            recovery.newPassword.confirmation = password
            return Task { await recovery.submit() }
        }
    }

    @Test func newRecoveryKeyStaysVisibleAfterLock() async throws {
        let service = InMemoryVaultService()
        let model = AppModel(service: service)
        await model.start()
        guard case .setup(let setup) = model.phase else { throw WrongPhase() }
        setup.newPassword.password = password
        setup.newPassword.confirmation = password
        await setup.submit()
        await model.lock()
        await #expect(throws: VaultError.locked) { try await service.children(of: nil) }
        guard case .recoveryKey(let recoveryKey) = model.phase else { throw WrongPhase() }
        recoveryKey.isWrittenDown = true
        recoveryKey.confirm()
        _ = try unlockModel(model)
    }

    @Test func lockDuringCreationShowsKeyAndLocks() async throws {
        let service = SlowVaultService(InMemoryVaultService())
        let model = AppModel(service: service)
        await model.start()
        guard case .setup(let setup) = model.phase else { throw WrongPhase() }
        setup.newPassword.password = password
        setup.newPassword.confirmation = password
        let submitting = Task { await setup.submit() }
        await service.waitUntilStarted()
        await model.lock()
        await service.finish()
        await submitting.value
        guard case .recoveryKey(let recoveryKey) = model.phase else { throw WrongPhase() }
        await #expect(throws: VaultError.locked) { try await service.vault.children(of: nil) }
        recoveryKey.isWrittenDown = true
        recoveryKey.confirm()
        _ = try unlockModel(model)
    }

    /// The lock that follows a late unlocking runs in its own task.
    private func waitUntilLocked(_ service: InMemoryVaultService) async {
        for _ in 0..<500 {
            do {
                _ = try await service.children(of: nil)
                try await Task.sleep(for: .milliseconds(10))
            } catch { return }
        }
        Issue.record("The vault stayed unlocked")
    }

    // MARK: Inactivity

    private final class Clock {
        var now = ContinuousClock.now
        var expiredCount = 0
    }

    private func withDefaults(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        try await body(MemoryDefaults())
    }

    private func autoLock(_ defaults: UserDefaults, _ clock: Clock) -> AutoLock {
        AutoLock(defaults: defaults, minute: .seconds(60), now: { clock.now }, onExpire: { clock.expiredCount += 1 })
    }

    @Test func activityPostponesLock() async throws {
        try await withDefaults { defaults in
            let clock = Clock()
            let lock = autoLock(defaults, clock)
            #expect(lock.minutes == 5)
            lock.registerActivity()
            clock.now += .seconds(299)
            #expect(!lock.expireIfIdle())
            lock.registerActivity()
            clock.now += .seconds(299)
            #expect(!lock.expireIfIdle())
            clock.now += .seconds(1)
            // An activity that comes too late locks instead of postponing.
            lock.registerActivity()
            #expect(clock.expiredCount == 1)
            #expect(!lock.isWaiting)
            lock.registerActivity()
            #expect(lock.isWaiting)
            #expect(clock.expiredCount == 1)
        }
    }

    @Test func runningVideoPostponesLock() async throws {
        try await withDefaults { defaults in
            let clock = Clock()
            let lock = autoLock(defaults, clock)
            lock.registerActivity()
            clock.now += .seconds(200)
            lock.videoChanged(isRunning: true)
            clock.now += .seconds(7200)
            #expect(!lock.expireIfIdle())
            // Paused, stalled or at the end: the whole time runs from now.
            lock.videoChanged(isRunning: false)
            lock.videoChanged(isRunning: false)
            clock.now += .seconds(299)
            #expect(!lock.expireIfIdle())
            clock.now += .seconds(1)
            // Too late, as any other activity.
            lock.videoChanged(isRunning: true)
            #expect(clock.expiredCount == 1)
            lock.videoChanged(isRunning: false)
            #expect(clock.expiredCount == 1)
            #expect(!lock.isWaiting)
        }
    }

    /// Covering pauses the video, but the player says so only after the app went to the background.
    @Test func videoStoppedInBackgroundDoesNotStartTime() async throws {
        try await withDefaults { defaults in
            let lock = autoLock(defaults, Clock())
            lock.videoChanged(isRunning: true)
            #expect(lock.isWaiting)
            lock.pause()
            lock.videoChanged(isRunning: false)
            #expect(!lock.isWaiting)
        }
    }

    @Test func timeIsStoredAndAppliesAtOnce() async throws {
        try await withDefaults { defaults in
            let clock = Clock()
            let lock = autoLock(defaults, clock)
            lock.registerActivity()
            clock.now += .seconds(100)
            lock.minutes = 1
            #expect(clock.expiredCount == 0)
            clock.now += .seconds(60)
            #expect(lock.expireIfIdle())
            #expect(autoLock(defaults, clock).minutes == 1)
            defaults.set(100_000, forKey: "autoLockMinutes")
            #expect(autoLock(defaults, clock).minutes == 5)
        }
    }

    @Test(.timeLimit(.minutes(1))) func waitingEndsByItself() async throws {
        try await withDefaults { defaults in
            await withCheckedContinuation { continuation in
                var lock: AutoLock?
                lock = AutoLock(
                    defaults: defaults, minute: .milliseconds(10), now: { .now },
                    onExpire: {
                        lock = nil
                        continuation.resume()
                    })
                lock?.registerActivity()
            }
        }
    }

    // MARK: Mac

    #if os(macOS)
    /// Made-up notification centers, so nothing really locks or sleeps.
    private struct Centers {
        let workspace = NotificationCenter()
        let distributed = NotificationCenter()
        let app = NotificationCenter()
    }

    private func monitor(
        _ model: AppModel, _ defaults: UserDefaults, _ centers: Centers, windows: @escaping () -> [NSWindow]
    ) -> MacLockMonitor {
        let autoLock = AutoLock(defaults: defaults, onExpire: {})
        let monitor = MacLockMonitor(
            model: model, autoLock: autoLock,
            backgroundLock: BackgroundLock(model: model, autoLock: autoLock, defaults: defaults),
            workspaceCenter: centers.workspace, distributedCenter: centers.distributed, appCenter: centers.app,
            windows: windows)
        monitor.observe()
        return monitor
    }

    @Test func eventsOfMacLock() async throws {
        try await withDefaults { defaults in
            let service = InMemoryVaultService(password: password)
            let model = try await unlockedModel(service)
            let centers = Centers()
            let window = WindowStub()
            let monitor = monitor(model, defaults, centers, windows: { [window] })
            for (center, name) in [
                (centers.distributed, MacLockMonitor.screenIsLocked),
                (centers.workspace, NSWorkspace.sessionDidResignActiveNotification),
                (centers.workspace, NSWorkspace.willSleepNotification),
            ] {
                center.post(name: name, object: nil)
                let unlock = try unlockModel(model)
                await waitUntilLocked(service)
                unlock.password = password
                await unlock.submit()
                #expect(isUnlocked(model), "\(name)")
            }
            withExtendedLifetime(monitor) {}
        }
    }

    /// The Mac may sleep as soon as the handler returns.
    @Test func keysAreWipedBeforeSleep() async throws {
        try await withDefaults { defaults in
            let service = SlowVaultService(InMemoryVaultService(password: password))
            await service.finish()
            let model = try await unlockedModel(service)
            let centers = Centers()
            let window = WindowStub()
            let monitor = monitor(model, defaults, centers, windows: { [window] })
            centers.workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
            #expect(service.finishedLocks.value == 1)
            withExtendedLifetime(monitor) {}
        }
    }

    @Test func windowIsCoveredWhileAppIsNotActive() async throws {
        try await withDefaults { defaults in
            let model = AppModel(service: InMemoryVaultService(password: password))
            let centers = Centers()
            let window = WindowStub()
            let monitor = monitor(model, defaults, centers, windows: { [window] })
            #expect(!model.isCovered)
            centers.app.post(name: NSApplication.willResignActiveNotification, object: nil)
            #expect(model.isCovered)
            centers.app.post(name: NSApplication.didBecomeActiveNotification, object: nil)
            #expect(!model.isCovered)
            withExtendedLifetime(monitor) {}
        }
    }

    /// Never ordered on the screen; a real sheet would have to be.
    private final class Sheet: NSWindow {
        override var sheetParent: NSWindow? { parentOfSheet }
        var parentOfSheet: NSWindow?
    }

    private final class Windows {
        var all: [NSWindow] = []
    }

    private func window<Window: NSWindow>(_ type: Window.Type, _ style: NSWindow.StyleMask = .titled) -> Window {
        let window = Window(
            contentRect: CGRect(x: 0, y: 0, width: 100, height: 100), styleMask: style, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return window
    }

    private func sheet(of parent: NSWindow) -> Sheet {
        let sheet = window(Sheet.self)
        sheet.parentOfSheet = parent
        return sheet
    }

    /// The main run loop goes around as in the app.
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// For example the result of an import that ends while the user works in another app.
    @Test func windowsPresentedWhileCoveredStayHidden() async throws {
        try await withDefaults { defaults in
            let main = WindowStub()
            let windows = Windows()
            windows.all = [main]
            let centers = Centers()
            let model = AppModel(service: InMemoryVaultService(password: password))
            let monitor = monitor(model, defaults, centers, windows: { windows.all })
            centers.app.post(name: NSApplication.willResignActiveNotification, object: nil)

            // A sheet or an alert, a panel for saving, and a popover, a menu or a tooltip.
            let presented = [sheet(of: main), window(NSPanel.self), window(NSWindow.self, .borderless)]
            windows.all += presented
            try await waitUntil { presented.allSatisfy { $0.alphaValue == 0 } }
            #expect(presented.map(\.alphaValue) == [0, 0, 0])
            #expect(main.alphaValue == 1)

            // The system may still animate the window in.
            for alpha in [0.5, 1] {
                presented[0].alphaValue = alpha
                try await waitUntil { presented[0].alphaValue == 0 }
                #expect(presented[0].alphaValue == 0)
            }

            centers.app.post(name: NSApplication.didBecomeActiveNotification, object: nil)
            #expect(presented.map(\.alphaValue) == [1, 1, 1])
            let later = sheet(of: main)
            windows.all.append(later)
            try await Task.sleep(for: .milliseconds(50))
            #expect(later.alphaValue == 1)
            withExtendedLifetime(monitor) {}
        }
    }

    @Test func closedSheetDoesNotBlockTheOthers() async throws {
        try await withDefaults { defaults in
            let main = WindowStub()
            let (closed, open) = (sheet(of: main), sheet(of: main))
            open.alphaValue = 0.75
            let windows = Windows()
            windows.all = [main, closed, open]
            let centers = Centers()
            let model = AppModel(service: InMemoryVaultService(password: password))
            let monitor = monitor(model, defaults, centers, windows: { windows.all })
            for _ in 0..<2 {
                centers.app.post(name: NSApplication.willResignActiveNotification, object: nil)
                #expect(open.alphaValue == 0)
                closed.parentOfSheet = nil
                closed.close()
                windows.all = [main, open]
                centers.app.post(name: NSApplication.didBecomeActiveNotification, object: nil)
                #expect(abs(open.alphaValue - 0.75) < 0.01)
                // AppKit may present the same window again.
                #expect(closed.alphaValue == 1)
            }
            withExtendedLifetime(monitor) {}
        }
    }
    #endif
}
