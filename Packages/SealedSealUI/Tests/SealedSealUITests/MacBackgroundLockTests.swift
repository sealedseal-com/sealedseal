#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Locking on the Mac when the app goes to the background, with made-up notifications, windows and time.
@MainActor @Suite(.timeLimit(.minutes(1))) final class MacBackgroundLockTests {
    private struct WrongPhase: Error {}
    @MainActor private final class Clock { var now = ContinuousClock.now }
    @MainActor private final class Windows { var all: [NSWindow] = [] }
    private typealias ImportReport = @Sendable (ImportStep) -> Void
    private typealias ExportReport = @Sendable (ExportStep) -> Void

    private static let password = "made-up password"

    private let directory = FileManager.default.testDirectory.appending(path: UUID().uuidString)
    private let vault = InMemoryVaultService(password: MacBackgroundLockTests.password)
    private let hooked: HookedVault
    private let model: AppModel
    private let autoLock: AutoLock
    private let lock: BackgroundLock
    private let monitor: MacLockMonitor
    private let clock = Clock()
    private let center = NotificationCenter()
    private let window = WindowStub()
    private let windows = Windows()
    private let released: AsyncStream<Void>
    private let release: AsyncStream<Void>.Continuation

    init() async throws {
        (released, release) = AsyncStream.makeStream(of: Void.self)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        hooked = HookedVault(vault)
        let model = AppModel(service: hooked, sharingSource: SharingStub())
        self.model = model
        let defaults = MemoryDefaults()
        // The timers never end during a test, unless the time is over when they start.
        autoLock = AutoLock(
            defaults: defaults, minute: .seconds(60), now: { [clock] in clock.now },
            onExpire: { model.beginLocking() })
        model.autoLock = autoLock
        lock = BackgroundLock(
            model: model, defaults: defaults, minute: .seconds(60), now: { [clock] in clock.now },
            holdLimit: autoLock)
        windows.all = [window]
        monitor = MacLockMonitor(
            model: model, autoLock: autoLock, backgroundLock: lock, workspaceCenter: NotificationCenter(),
            distributedCenter: NotificationCenter(), appCenter: center, windows: { [windows] in windows.all })
        monitor.observe()
        await model.start()
        _ = try await unlock()
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func unlock() async throws -> VaultBrowser {
        guard case .locked(let unlock) = model.phase else { throw WrongPhase() }
        unlock.password = Self.password
        await unlock.submit()
        return try browser()
    }

    private func browser() throws -> VaultBrowser {
        guard case .unlocked(let browser) = model.phase else { throw WrongPhase() }
        return browser
    }

    private var isUnlocked: Bool { if case .unlocked = model.phase { true } else { false } }

    private func post(_ name: Notification.Name, _ object: NSWindow? = nil) { center.post(name: name, object: object) }
    private func leave() { post(NSApplication.willResignActiveNotification) }
    private func comeBack() { post(NSApplication.didBecomeActiveNotification) }

    private func wait(
        for what: Comment, at location: SourceLocation = #_sourceLocation, until condition: () async -> Bool
    ) async throws {
        let end = ContinuousClock.now + .seconds(20)
        while await !condition() {
            try #require(ContinuousClock.now < end, "Waited too long for \(what)", sourceLocation: location)
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Lets everything that is ready on the main actor run, also a timer whose time is over.
    private func settle() async { for _ in 0..<100 { await Task.yield() } }

    /// The time is over while the app is still in the background. The real timer would notice it by itself.
    private func letTimerLook() async {
        lock.sceneChanged(to: .background)
        await settle()
    }

    // MARK: The ways to the background

    enum Way: CaseIterable { case anotherApp, hiding, minimizing, closing }

    private func leave(by way: Way) {
        switch way {
        case .anotherApp: leave()
        case .hiding: post(NSApplication.didHideNotification)
        case .minimizing: post(NSWindow.willMiniaturizeNotification, window)
        case .closing: post(NSWindow.willCloseNotification, window)
        }
    }

    private func finishLeaving(by way: Way) {
        switch way {
        case .anotherApp, .hiding: break
        case .minimizing:
            // Comes during the animation, when the window is still visible.
            post(NSWindow.didChangeOcclusionStateNotification, window)
            #expect(model.isCovered)
            window.isInDock = true
            post(NSWindow.didMiniaturizeNotification, window)
        case .closing:
            window.isShown = false
            post(NSWindow.didChangeOcclusionStateNotification, window)
        }
    }

    private func comeBack(from way: Way) {
        (window.isInDock, window.isShown) = (false, true)
        switch way {
        case .anotherApp: comeBack()
        case .hiding: post(NSApplication.didUnhideNotification)
        case .minimizing: post(NSWindow.didDeminiaturizeNotification, window)
        case .closing: post(NSWindow.didBecomeKeyNotification, window)
        }
    }

    @Test(arguments: Way.allCases) func everyWayLocksAtOnce(way: Way) async throws {
        #expect(lock.minutes == 0)
        leave(by: way)
        #expect(!isUnlocked && model.isCovered)
        finishLeaving(by: way)
        #expect(model.isCovered)
        try await wait(for: "the keys to be wiped") { (try? await self.vault.children(of: nil)) == nil }
        comeBack(from: way)
        #expect(!isUnlocked && !model.isCovered)
    }

    @Test(arguments: Way.allCases) func delayCountsFromLeaving(way: Way) async throws {
        lock.minutes = 2
        leave(by: way)
        finishLeaving(by: way)
        clock.now += .seconds(119)
        await letTimerLook()
        #expect(isUnlocked && model.isCovered)
        comeBack(from: way)
        #expect(isUnlocked && !model.isCovered)
        // The next stay counts from the beginning.
        clock.now += .seconds(60)
        leave(by: way)
        finishLeaving(by: way)
        clock.now += .seconds(119)
        await letTimerLook()
        #expect(isUnlocked)
        clock.now += .seconds(1)
        await letTimerLook()
        #expect(!isUnlocked && model.isCovered)
    }

    /// The timer was late. The return must not show anything.
    @Test func returnAfterDelayLocks() async throws {
        lock.minutes = 1
        leave()
        clock.now += .seconds(60)
        comeBack()
        #expect(!isUnlocked && !model.isCovered)
    }

    @Test func ownWindowsAreNotBackground() async throws {
        let settings = WindowStub()
        let sheet = NSPanel(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        windows.all += [settings, sheet]
        for other in [settings, sheet] {
            post(NSWindow.didResignKeyNotification, window)
            post(NSWindow.didBecomeKeyNotification, other)
            post(NSWindow.willCloseNotification, other)
            windows.all.removeAll { $0 === other }
            post(NSWindow.didBecomeKeyNotification, window)
        }
        // A window covered by another one says so.
        post(NSWindow.didChangeOcclusionStateNotification, window)
        #expect(isUnlocked && !model.isCovered)

        // One of two windows is still there, a panel alone is not enough.
        windows.all = [window, settings, sheet]
        post(NSWindow.didBecomeKeyNotification, settings)
        post(NSWindow.willMiniaturizeNotification, window)
        #expect(isUnlocked && !model.isCovered)
        post(NSWindow.willCloseNotification, settings)
        #expect(!isUnlocked && model.isCovered)
    }

    /// Shown again in the background, the window stays covered until the app is active.
    @Test func allReasonsMustEnd() async throws {
        lock.minutes = 5
        leave(by: .minimizing)
        finishLeaving(by: .minimizing)
        leave()
        comeBack(from: .minimizing)
        #expect(model.isCovered)
        comeBack()
        #expect(isUnlocked && !model.isCovered)
    }

    @Test func inactivityCountsAlsoInBackground() async throws {
        lock.minutes = 5
        autoLock.minutes = 1
        leave()
        #expect(autoLock.isWaiting)
        clock.now += .seconds(60)
        #expect(autoLock.expireIfIdle())
        #expect(!isUnlocked)
    }

    @Test func settingIsStoredAndReadOnMac() async throws {
        let defaults = MemoryDefaults()
        #expect(BackgroundLock(model: model, autoLock: autoLock, defaults: defaults).minutes == 0)
        BackgroundLock(model: model, autoLock: autoLock, defaults: defaults).minutes = 5
        #expect(BackgroundLock(model: model, autoLock: autoLock, defaults: defaults).minutes == 5)
    }

    // MARK: Import

    /// Returns when the only file is being imported. It goes on after `release`.
    private func startImport() async throws -> (importing: Task<Void, Never>, report: ImportReport) {
        let file = directory.appending(path: "a.txt")
        try Data(repeating: 7, count: 100).write(to: file)
        let (started, start) = AsyncStream.makeStream(of: ImportReport.self)
        await hooked.setDuringImport { [released] _, report in
            start.yield(report)
            await Task { for await _ in released { break } }.value
        }
        let browser = try browser()
        let importing = Task { await browser.importFiles([file], into: nil) }
        for await report in started { return (importing, report) }
        throw WrongPhase()
    }

    @Test(arguments: [0, 2]) func importIsFinishedFirst(minutes: Int) async throws {
        lock.minutes = minutes
        let (importing, report) = try await startImport()
        leave()
        #expect(isUnlocked && model.isCovered)
        // Much longer than the limit of 5 minutes.
        for part in 1...5 {
            clock.now += .seconds(299)
            report(.encrypting(Double(part) / 10))
            await settle()
            await letTimerLook()
            #expect(isUnlocked && model.isCovered)
        }
        release.yield()
        await importing.value
        try await wait(for: "the lock") { !self.isUnlocked }
        #expect(model.isCovered && model.unreportedFileCount == 0)
        comeBack()
        let next = try await unlock()
        await next.reload()
        #expect(next.items.map(\.name) == ["a.txt"])
    }

    /// The work ended sooner than the chosen time.
    @Test func delayGoesOnAfterShortImport() async throws {
        lock.minutes = 2
        let (importing, _) = try await startImport()
        leave()
        clock.now += .seconds(100)
        release.yield()
        await importing.value
        await settle()
        #expect(isUnlocked)
        clock.now += .seconds(20)
        await letTimerLook()
        #expect(!isUnlocked)
    }

    @Test func importThatStandsStillDoesNotHoldOffLock() async throws {
        let (importing, report) = try await startImport()
        report(.downloading(0.4))
        await settle()
        leave()
        clock.now += .seconds(200)
        // Events over the covered window are an activity, but not of the import.
        model.registerActivity()
        report(.downloading(0.4))
        await settle()
        clock.now += .seconds(99)
        await letTimerLook()
        #expect(isUnlocked)
        clock.now += .seconds(1)
        // Too late.
        report(.downloading(0.5))
        await settle()
        #expect(!isUnlocked)
        release.yield()
        await importing.value
        #expect(model.unreportedFileCount == 1)
    }

    @Test func returnDuringImportCancelsLock() async throws {
        let (importing, _) = try await startImport()
        leave()
        clock.now += .seconds(200)
        comeBack()
        #expect(isUnlocked && !model.isCovered)
        release.yield()
        await importing.value
        await settle()
        #expect(isUnlocked)
        #expect(try browser().importOutcome?.originals.count == 1)
        leave()
        #expect(!isUnlocked)
    }

    @Test func screenLockDoesNotWaitForImport() async throws {
        let (importing, _) = try await startImport()
        leave()
        await model.beginLocking().value
        #expect(!isUnlocked)
        release.yield()
        await importing.value
        comeBack()
        _ = try await unlock()
        // Nothing of the old session holds off the next lock.
        leave()
        #expect(!isUnlocked)
    }
}

// MARK: Files dragged out

extension MacBackgroundLockTests {
    /// What another app does with a dropped file. Returns whether it got it.
    private func receive(_ entry: CatalogEntry, of drag: ItemsDrag) -> Task<Bool, Never> {
        let target = directory.appending(path: entry.name)
        return Task {
            do { try await drag.write(entry.id, to: target) } catch { return false }
            return true
        }
    }

    private func startDrag(of names: String...) async throws -> (ItemsDrag, [CatalogEntry]) {
        var files: [CatalogEntry] = []
        for name in names { files.append(try await vault.addFile(named: name, content: Data(name.utf8))) }
        let browser = try browser()
        await browser.reload()
        return (try #require(browser.startDrag(of: files)), files)
    }

    /// Every export waits for `release` after it gives the way to report progress.
    private func holdExports() async -> AsyncStream<ExportReport> {
        let (started, start) = AsyncStream.makeStream(of: ExportReport.self)
        await hooked.setDuringExport { [released] _, _, report in
            start.yield(report)
            await Task { for await _ in released { break } }.value
        }
        return started
    }

    private func next(_ started: AsyncStream<ExportReport>) async throws -> ExportReport {
        for await report in started { return report }
        throw WrongPhase()
    }

    /// The other app is active before it asks for the files, and asks for the next one after it has got the first.
    @Test func draggedFilesAreWrittenBeforeLock() async throws {
        let (drag, files) = try await startDrag(of: "a.txt", "b.txt")
        let started = await holdExports()
        // For example Cmd+Tab during the drag.
        leave()
        #expect(isUnlocked && model.isCovered)
        drag.end(with: .copy)
        await settle()
        #expect(isUnlocked)
        let first = receive(files[0], of: drag)
        try await wait(for: "the question") { (try? self.browser())?.exportQuestion === drag }
        // The question waits much longer than the other app may take to ask for a file.
        clock.now += .seconds(250)
        await letTimerLook()
        #expect(isUnlocked)
        drag.answer(true)
        let report = try await next(started)
        for part in 1...3 {
            clock.now += .seconds(200)
            report(.writing(Double(part) / 10))
            await settle()
            await letTimerLook()
            #expect(isUnlocked)
        }
        release.yield()
        #expect(await first.value)
        await settle()
        #expect(isUnlocked)
        let second = receive(files[1], of: drag)
        _ = try await next(started)
        release.yield()
        #expect(await second.value)
        try await wait(for: "the lock") { !self.isUnlocked }
        #expect(try String(contentsOf: directory.appending(path: "b.txt"), encoding: .utf8) == "b.txt")
    }

    /// The same for a file exported from the menu.
    @Test(arguments: [false, true]) func exportHoldsOffLockOnlyWhileItMoves(isMoving: Bool) async throws {
        let (drag, files) = try await startDrag(of: "a.txt")
        drag.end(with: [])
        let started = await holdExports()
        let browser = try browser()
        let target = directory.appending(path: "a.txt")
        let exporting = Task { await browser.export(files[0].id, to: target) }
        let report = try await next(started)
        leave()
        clock.now += .seconds(200)
        autoLock.registerActivity()
        report(.writing(isMoving ? 0.5 : 0))
        await settle()
        clock.now += .seconds(100)
        await letTimerLook()
        #expect(isUnlocked == isMoving)
        release.yield()
        await exporting.value
        try await wait(for: "the lock") { !self.isUnlocked }
        #expect(!browser.isExporting)
    }

    /// The lock for inactivity does not wait for an export, as before.
    @Test func exportDoesNotHoldOffInactivity() async throws {
        let (drag, files) = try await startDrag(of: "a.txt")
        drag.end(with: [])
        let started = await holdExports()
        let browser = try browser()
        let target = directory.appending(path: "a.txt")
        let exporting = Task { await browser.export(files[0].id, to: target) }
        let report = try await next(started)
        leave()
        clock.now += .seconds(299)
        report(.writing(0.5))
        await settle()
        #expect(isUnlocked)
        clock.now += .seconds(1)
        #expect(autoLock.expireIfIdle())
        #expect(!isUnlocked)
        release.yield()
        await exporting.value
    }

    @Test func questionWaitsAtMostForLimit() async throws {
        let (drag, files) = try await startDrag(of: "a.txt")
        drag.end(with: .copy)
        let received = receive(files[0], of: drag)
        try await wait(for: "the question") { (try? self.browser())?.exportQuestion === drag }
        leave()
        clock.now += .seconds(299)
        await letTimerLook()
        #expect(isUnlocked)
        clock.now += .seconds(1)
        await letTimerLook()
        #expect(!isUnlocked)
        #expect(await !received.value)
    }

    @Test func refusedQuestionLocksAtOnce() async throws {
        let (drag, files) = try await startDrag(of: "a.txt")
        drag.end(with: .copy)
        let received = receive(files[0], of: drag)
        try await wait(for: "the question") { (try? self.browser())?.exportQuestion === drag }
        leave()
        drag.answer(false)
        #expect(await !received.value)
        try await wait(for: "the lock") { !self.isUnlocked }
    }

    /// The other app took only the kind of the items and never asks for a file.
    @Test func dropWithoutRequestHoldsOffLockForMoment() async throws {
        let (drag, _) = try await startDrag(of: "a.txt")
        drag.end(with: .copy)
        leave()
        await settle()
        #expect(isUnlocked)
        clock.now += BackgroundHold.moment
        await letTimerLook()
        #expect(!isUnlocked)
    }

    @Test func endedDragDoesNotHoldOffLock() async throws {
        let (drag, _) = try await startDrag(of: "a.txt")
        drag.end(with: [])
        leave()
        #expect(!isUnlocked)
    }

    // MARK: The prompt of the system

    /// The prompt makes another process active. The answer comes before the app is active again.
    @Test(arguments: [true, false]) func promptIsNotBackground(comesBack: Bool) async throws {
        await model.lock()
        await vault.setBiometrics(BiometricStatus(method: .touchID, isReady: true, key: .on))
        await vault.holdPrompts()
        guard case .locked(let unlock) = model.phase else { throw WrongPhase() }
        await unlock.refreshBiometrics()
        let unlocking = Task { await unlock.unlockWithBiometrics() }
        try await wait(for: "the prompt") { await self.vault.promptCount == 1 }
        leave()
        #expect(model.isCovered)
        await settle()
        await vault.answerPrompts()
        await unlocking.value
        await settle()
        #expect(isUnlocked && model.isCovered)
        if comesBack {
            comeBack()
            #expect(isUnlocked && !model.isCovered)
            // The prompt does not postpone the next lock.
            leave()
        } else {
            clock.now += BackgroundHold.moment
            await letTimerLook()
        }
        #expect(!isUnlocked)
    }
}
#endif
