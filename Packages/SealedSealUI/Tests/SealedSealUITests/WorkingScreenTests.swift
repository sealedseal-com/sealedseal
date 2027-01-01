import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// The screen stays on while an import or the preparation of files for other apps moves, and never longer.
@MainActor @Suite(.timeLimit(.minutes(1))) final class WorkingScreenTests {
    private struct WrongPhase: Error {}
    @MainActor private final class Clock { var now = ContinuousClock.now }
    /// What the app told the system about the screen.
    @MainActor private final class Screen {
        var changes: [Bool] = []
        var isOn: Bool { changes.last ?? false }
    }

    private static let password = "made-up password"

    private let directory = FileManager.default.testDirectory.appending(path: UUID().uuidString)
    private let service = InMemoryVaultService(password: WorkingScreenTests.password)
    private let clock = Clock()
    private let screen = Screen()
    private let model: AppModel
    private let autoLock: AutoLock
    private let background: BackgroundLock
    private let importing = Gate()
    private let sharing = Gate()

    /// Holds every file of one kind of work until `release`, whether it is cancelled or not.
    private struct Gate: Sendable {
        /// Gets the way to report a part of the file, from 0 to 1, when it starts.
        let started: AsyncStream<@Sendable (Double) -> Void>
        let start: AsyncStream<@Sendable (Double) -> Void>.Continuation
        let released: AsyncStream<Void>
        let release: AsyncStream<Void>.Continuation

        init() {
            (started, start) = AsyncStream.makeStream()
            (released, release) = AsyncStream.makeStream()
        }

        func hold(_ report: @escaping @Sendable (Double) -> Void) async {
            start.yield(report)
            await Task { for await _ in released { break } }.value
        }
    }

    @MainActor private struct Running {
        let task: Task<Void, Never>
        let report: @Sendable (Double) -> Void
        let gate: Gate

        /// Reports come through the main actor, in any order; this waits for one.
        func move(to part: Double) async {
            report(part)
            for _ in 0..<50 { await Task.yield() }
        }

        func finish() async {
            gate.release.yield()
            await task.value
        }
    }

    init() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let hooked = HookedVault(service)
        let defaults = MemoryDefaults()
        let model = AppModel(
            service: hooked, sharingSource: SharingStub(), clipboard: RecoveryKeyClipboard(),
            copies: ReadableCopies(folder: directory.appending(path: "SharedOut"), setProtection: { _, _ in }))
        self.model = model
        // The timers never end during a test.
        autoLock = AutoLock(
            defaults: defaults, minute: .seconds(60), now: { [clock] in clock.now },
            keepScreenOn: { [screen] in screen.changes.append($0) }, onExpire: { model.beginLocking() })
        background = BackgroundLock(
            model: model, defaults: defaults, minute: .seconds(60), now: { [clock] in clock.now })
        model.autoLock = autoLock
        await hooked.setDuringImport { [importing] _, report in
            await importing.hold { report(.encrypting($0)) }
        }
        await hooked.setDuringExport { [sharing] _, _, report in
            await sharing.hold { report(.writing($0)) }
        }
        await model.start()
        guard case .locked(let unlock) = model.phase else { throw WrongPhase() }
        unlock.password = Self.password
        await unlock.submit()
        #expect(isUnlocked)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private var isUnlocked: Bool { if case .unlocked = model.phase { true } else { false } }

    private func browser() throws -> VaultBrowser {
        guard case .unlocked(let browser) = model.phase else { throw WrongPhase() }
        return browser
    }

    /// Returns when the first file is held.
    private func start(_ work: LongWork) async throws -> Running {
        let content = Data(repeating: 7, count: 100)
        let task: Task<Void, Never>
        let gate: Gate
        switch work {
        case .importing:
            let source = directory.appending(path: "a.txt")
            try content.write(to: source)
            let browser = try browser()
            task = Task { await browser.importFiles([source], into: nil) }
            gate = importing
        case .sharingOut:
            let entry = try await service.addFile(named: "b.txt", content: content, into: nil)
            task = try #require(model.shareOut.confirm([entry]))
            gate = sharing
        // See `PhotoOriginalsTests`.
        case .checkingPhotos: throw WrongPhase()
        }
        for await report in gate.started { return Running(task: task, report: report, gate: gate) }
        throw WrongPhase()
    }

    private func cancel(_ work: LongWork) throws {
        switch work {
        case .importing: try browser().cancelImport()
        case .sharingOut: model.shareOut.cancelPreparation()
        case .checkingPhotos: throw WrongPhase()
        }
    }

    // MARK: One work

    @Test(arguments: [LongWork.importing, .sharingOut]) func staysOnFromProgressToEnd(work: LongWork) async throws {
        let running = try await start(work)
        #expect(screen.changes.isEmpty)
        for part in 1...5 {
            await running.move(to: Double(part) / 5)
            #expect(screen.changes == [true])
            clock.now += .seconds(299)
            autoLock.screen.update()
        }
        #expect(screen.changes == [true])
        await running.finish()
        #expect(!screen.isOn && isUnlocked)
        // A late report turns nothing on.
        await running.move(to: 1)
        #expect(!screen.isOn)
    }

    /// The user touches the screen, so the vault stays open, but the work does not move.
    @Test(arguments: [LongWork.importing, .sharingOut])
    func stalledWorkLetsScreenGoUntilItMoves(work: LongWork) async throws {
        let running = try await start(work)
        await running.move(to: 0.5)
        clock.now += .seconds(200)
        model.registerActivity()
        await running.move(to: 0.5)
        clock.now += .seconds(99)
        autoLock.screen.update()
        #expect(screen.isOn)
        clock.now += .seconds(1)
        autoLock.screen.update()
        #expect(!screen.isOn && isUnlocked)
        await running.move(to: 0.6)
        #expect(screen.isOn)
        await running.finish()
        #expect(!screen.isOn)
    }

    @Test(arguments: [LongWork.importing, .sharingOut]) func failureLetsScreenGo(work: LongWork) async throws {
        let running = try await start(work)
        await running.move(to: 0.5)
        #expect(screen.isOn)
        await service.setFailure(.diskFull, for: work == .importing ? .importFile : .export)
        await running.finish()
        #expect(!screen.isOn && isUnlocked)
        if work == .importing {
            #expect(try browser().importOutcome?.failures.count == 1)
        } else {
            #expect(model.shareOut.problem == .diskFull)
        }
    }

    /// At once, although the current file still ends.
    @Test(arguments: [LongWork.importing, .sharingOut]) func cancellingLetsScreenGo(work: LongWork) async throws {
        let running = try await start(work)
        await running.move(to: 0.5)
        #expect(screen.isOn)
        try cancel(work)
        #expect(!screen.isOn)
        await running.move(to: 0.7)
        #expect(!screen.isOn)
        await running.finish()
        #expect(!screen.isOn && isUnlocked)
    }

    /// Files added after a cancellation are a new work.
    @Test func importAfterCancellationKeepsScreenOn() async throws {
        let first = try await start(.importing)
        await first.move(to: 0.5)
        try cancel(.importing)
        let source = directory.appending(path: "c.txt")
        try Data(repeating: 7, count: 100).write(to: source)
        await (try browser()).importFiles([source], into: nil)
        #expect(!screen.isOn)
        importing.release.yield()
        for await report in importing.started {
            let second = Running(task: first.task, report: report, gate: importing)
            await second.move(to: 0.5)
            #expect(screen.isOn)
            await second.finish()
            break
        }
        #expect(!screen.isOn)
    }

    // MARK: Lock and leaving the app

    enum Reason: CaseIterable { case button, device, inactivity, background, service }

    @Test(arguments: [LongWork.importing, .sharingOut], Reason.allCases)
    func everyLockLetsScreenGo(work: LongWork, reason: Reason) async throws {
        let running = try await start(work)
        await running.move(to: 0.5)
        #expect(screen.isOn)
        switch reason {
        case .button: try browser().lock()
        case .device: await background.deviceDidLock().value
        case .inactivity:
            clock.now += .seconds(300)
            #expect(autoLock.expireIfIdle())
        case .background: await background.sceneChanged(to: .background)?.value
        // The app finds out only from the error of the work.
        case .service:
            await service.lock()
            await running.finish()
        }
        #expect(!screen.isOn && !isUnlocked)
        if reason != .service {
            await running.move(to: 0.7)
            await running.finish()
        }
        if reason == .background { background.sceneChanged(to: .active) }
        #expect(!screen.isOn)
    }

    @Test(arguments: [LongWork.importing, .sharingOut]) func leavingAppLetsScreenGo(work: LongWork) async throws {
        background.minutes = 5
        let running = try await start(work)
        await running.move(to: 0.2)
        #expect(screen.isOn)
        // Under the Control Center the work goes on.
        background.sceneChanged(to: .inactive)
        #expect(!screen.isOn)
        await running.move(to: 0.4)
        #expect(!screen.isOn)
        background.sceneChanged(to: .active)
        #expect(screen.isOn)

        clock.now += .seconds(100)
        background.sceneChanged(to: .inactive)
        background.sceneChanged(to: .background)
        clock.now += .seconds(200)
        await running.move(to: 0.6)
        #expect(!screen.isOn)
        background.sceneChanged(to: .inactive)
        #expect(!screen.isOn)
        clock.now += .seconds(50)
        // The progress in the background counts, although a slow work may not move again soon.
        background.sceneChanged(to: .active)
        #expect(screen.isOn)
        // It ends while the app is away.
        background.sceneChanged(to: .inactive)
        await running.finish()
        background.sceneChanged(to: .active)
        #expect(!screen.isOn && isUnlocked)
    }

    // MARK: Together

    @Test(arguments: [LongWork.importing, .sharingOut]) func staysOnUntilLastWorkEnds(first: LongWork) async throws {
        let ending = try await start(first)
        let other = try await start(first == .importing ? .sharingOut : .importing)
        await ending.move(to: 0.5)
        await other.move(to: 0.5)
        await ending.finish()
        #expect(screen.changes == [true])
        await other.finish()
        #expect(!screen.isOn && isUnlocked)
    }

    /// The other work moves, which must not count for the one that stands still.
    @Test(arguments: [LongWork.importing, .sharingOut])
    func stalledWorkDoesNotKeepScreenOnAfterOther(stalled: LongWork) async throws {
        let standing = try await start(stalled)
        let other = try await start(stalled == .importing ? .sharingOut : .importing)
        await standing.move(to: 0.5)
        clock.now += .seconds(200)
        await other.move(to: 0.5)
        clock.now += .seconds(100)
        autoLock.screen.update()
        #expect(screen.isOn)
        try cancel(stalled == .importing ? .sharingOut : .importing)
        #expect(!screen.isOn && isUnlocked)
        await other.finish()
        await standing.finish()
        #expect(!screen.isOn)
    }

    // MARK: The rest

    /// The player keeps the screen on by itself, so the app must not tell the system anything then.
    @Test func videoDoesNotChangeAnything() async throws {
        autoLock.videoChanged(isRunning: true)
        clock.now += .seconds(1000)
        autoLock.screen.update()
        autoLock.videoChanged(isRunning: false)
        #expect(screen.changes.isEmpty)
    }

    @Test func shorterLimitCountsAtOnce() async throws {
        let running = try await start(.importing)
        await running.move(to: 0.5)
        clock.now += .seconds(60)
        autoLock.screen.update()
        #expect(screen.isOn)
        autoLock.minutes = 1
        #expect(!screen.isOn && isUnlocked)
        await running.finish()
    }

    /// With the real clock and nobody who asks.
    @Test func stalledWorkIsNoticedByItself() async {
        let (changes, change) = AsyncStream.makeStream(of: Bool.self)
        let working = WorkingScreen(limit: .milliseconds(20), now: { .now }, keepOn: { change.yield($0) })
        working.workDidProgress(.importing)
        var seen: [Bool] = []
        for await isOn in changes {
            seen.append(isOn)
            if !isOn { break }
        }
        #expect(seen == [true, false])
        withExtendedLifetime(working) {}
    }

    /// The wait began with the later time of the work that ended.
    @Test func stalledWorkIsNoticedAfterOtherEnds() async {
        let (changes, change) = AsyncStream.makeStream(of: Bool.self)
        let clock = Clock()
        clock.now = .now
        let start = clock.now
        // The real clock, moved forward by what the test adds.
        let working = WorkingScreen(
            limit: .seconds(600), now: { clock.now + start.duration(to: .now) }, keepOn: { change.yield($0) })
        working.workDidProgress(.importing)
        clock.now += .seconds(599)
        working.workDidProgress(.sharingOut)
        for _ in 0..<50 { await Task.yield() }
        working.workDidEnd(.sharingOut)
        for await isOn in changes where !isOn { break }
        withExtendedLifetime(working) {}
    }
}
