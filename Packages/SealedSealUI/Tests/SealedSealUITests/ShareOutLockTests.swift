import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// The preparation of files for other apps and the lock: its progress holds off the lock for inactivity, the open share
/// sheet does not.
@MainActor @Suite(.timeLimit(.minutes(1))) final class ShareOutLockTests {
    private struct WrongPhase: Error {}
    @MainActor private final class Clock { var now = ContinuousClock.now }
    private typealias Report = @Sendable (ExportStep) -> Void

    private static let password = "made-up password"

    private let service = InMemoryVaultService(password: ShareOutLockTests.password)
    private let hooked: HookedVault
    private let folder = FileManager.default.testDirectory.appending(path: "\(UUID().uuidString)/SharedOut")
    private let clock = Clock()
    private let model: AppModel
    private let autoLock: AutoLock
    private let background: BackgroundLock
    /// Gets the way to report progress when a file starts.
    private let started: AsyncStream<Report>
    private let released: AsyncStream<Void>
    private let release: AsyncStream<Void>.Continuation

    init() async throws {
        let (started, start) = AsyncStream.makeStream(of: Report.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        (self.started, self.released, self.release) = (started, released, release)
        try FileManager.default.createDirectory(
            at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        hooked = HookedVault(service)
        let defaults = MemoryDefaults()
        let model = AppModel(
            service: hooked, sharingSource: SharingStub(), clipboard: RecoveryKeyClipboard(),
            copies: ReadableCopies(folder: folder, setProtection: { _, _ in }))
        self.model = model
        // The timers never end during a test.
        autoLock = AutoLock(
            defaults: defaults, minute: .seconds(60), now: { [clock] in clock.now },
            onExpire: { model.beginLocking() })
        background = BackgroundLock(
            model: model, defaults: defaults, minute: .seconds(60), now: { [clock] in clock.now })
        model.autoLock = autoLock
        // Every file goes on only after `release`, whether it is cancelled or not.
        await hooked.setDuringExport { _, _, report in
            start.yield(report)
            await Task { for await _ in released { break } }.value
        }
        await model.start()
        guard case .locked(let unlock) = model.phase else { throw WrongPhase() }
        unlock.password = Self.password
        await unlock.submit()
        #expect(isUnlocked)
    }

    deinit { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

    private var isUnlocked: Bool { if case .unlocked = model.phase { true } else { false } }
    private var isSheetOpen: Bool { if case .sheet = model.shareOut.step { true } else { false } }
    private var isAnythingOnDisk: Bool { FileManager.default.fileExists(atPath: folder.path) }

    private func nextReport() async throws -> Report {
        for await report in started { return report }
        throw WrongPhase()
    }

    /// Returns when the first file is being prepared.
    private func startSharing(files count: Int = 1) async throws -> (preparing: Task<Void, Never>, report: Report) {
        var entries: [CatalogEntry] = []
        for number in 1...count {
            entries.append(
                try await service.addFile(named: "\(number).txt", content: Data(repeating: 7, count: 100), into: nil))
        }
        let preparing = try #require(model.shareOut.confirm(entries))
        return (preparing, try await nextReport())
    }

    /// Reports come through the main actor, in any order; this waits for one.
    private func send(_ step: ExportStep, with report: Report) async {
        report(step)
        for _ in 0..<50 { await Task.yield() }
    }

    /// The whole limit of 5 minutes runs, and `elapsed` of it is over.
    private func expectWholeTime(elapsed: Duration = .zero) {
        clock.now += .seconds(299) - elapsed
        #expect(!autoLock.expireIfIdle() && isUnlocked)
        clock.now += .seconds(1)
        #expect(autoLock.expireIfIdle() && !isUnlocked)
    }

    /// Also the end: the time starts again when the sheet opens, and the open sheet does not hold off the lock.
    @Test func progressHoldsOffLockButOpenSheetDoesNot() async throws {
        let (preparing, report) = try await startSharing()
        for part in 1...5 {
            clock.now += .seconds(299)
            await send(.downloading(Double(part) / 5), with: report)
        }
        for part in 1...5 {
            clock.now += .seconds(299)
            await send(.writing(Double(part) / 5), with: report)
        }
        #expect(!autoLock.expireIfIdle() && isUnlocked)
        clock.now += .seconds(299)
        release.yield()
        await preparing.value
        #expect(isSheetOpen && isAnythingOnDisk)
        // A late report is no progress any more.
        clock.now += .seconds(100)
        await send(.writing(1), with: report)
        expectWholeTime(elapsed: .seconds(100))
        #expect(model.shareOut.step == nil && !isAnythingOnDisk)
    }

    /// The same report again and a late one are no progress, and neither is the start of a download.
    @Test(arguments: [ExportStep.downloading(0), .downloading(0.2), .downloading(0.4), .writing(0.5)])
    func stalledPreparationLocks(repeated: ExportStep) async throws {
        let (preparing, report) = try await startSharing()
        await send(.downloading(0.4), with: report)
        if case .writing = repeated { await send(repeated, with: report) }
        clock.now += .seconds(200)
        await send(repeated, with: report)
        clock.now += .seconds(99)
        #expect(!autoLock.expireIfIdle())
        clock.now += .seconds(1)
        #expect(autoLock.expireIfIdle() && !isUnlocked)
        #expect(model.shareOut.step == nil && !isAnythingOnDisk)
        release.yield()
        await preparing.value
        #expect(model.shareOut.step == nil && model.shareOut.problem == nil && !isAnythingOnDisk)
    }

    @Test func startOfDownloadIsNoProgress() async throws {
        let (preparing, report) = try await startSharing()
        clock.now += .seconds(200)
        await send(.downloading(0), with: report)
        clock.now += .seconds(100)
        #expect(autoLock.expireIfIdle() && !isUnlocked)
        release.yield()
        await preparing.value
    }

    /// Late reports of a download must not take the shown progress back.
    @Test func progressNeverFalls() async throws {
        let (preparing, report) = try await startSharing()
        for (step, shown) in [
            (ExportStep.downloading(0.5), ExportStep.downloading(0.5)), (.downloading(0.2), .downloading(0.5)),
            (.writing(0.3), .writing(0.3)), (.downloading(1), .writing(0.3)), (.writing(0.1), .writing(0.3)),
        ] {
            await send(step, with: report)
            guard case .preparing(let preparation) = model.shareOut.step else { throw WrongPhase() }
            #expect(preparation.step == shown)
        }
        release.yield()
        await preparing.value
    }

    /// Also a file so small that nothing was reported about it.
    @Test func finishedFileIsProgress() async throws {
        let (preparing, _) = try await startSharing(files: 2)
        clock.now += .seconds(200)
        release.yield()
        _ = try await nextReport()
        clock.now += .seconds(200)
        #expect(!autoLock.expireIfIdle() && isUnlocked)
        release.yield()
        await preparing.value
        #expect(isSheetOpen)
    }

    @Test func failureStartsWholeTime() async throws {
        let (preparing, _) = try await startSharing()
        await service.setFailure(.contentDamaged(chunk: 1), for: .export)
        clock.now += .seconds(299)
        release.yield()
        await preparing.value
        #expect(model.shareOut.step == nil && model.shareOut.problem == .contentDamaged(chunk: 1))
        expectWholeTime()
    }

    @Test func cancellationStartsWholeTime() async throws {
        let (preparing, report) = try await startSharing()
        clock.now += .seconds(299)
        model.shareOut.cancelPreparation()
        #expect(model.shareOut.step == nil && !isAnythingOnDisk)
        // What still ends or reports after that does not count.
        clock.now += .seconds(200)
        await send(.writing(0.5), with: report)
        release.yield()
        await preparing.value
        expectWholeTime(elapsed: .seconds(200))
    }

    /// The timer can be late; progress or the end after the limit must not give the vault more time.
    @Test(arguments: [false, true]) func progressAfterLimitLocks(isEnd: Bool) async throws {
        let (preparing, report) = try await startSharing()
        clock.now += .seconds(300)
        if !isEnd {
            await send(.writing(0.5), with: report)
            #expect(!isUnlocked && model.shareOut.step == nil && !isAnythingOnDisk)
        }
        release.yield()
        await preparing.value
        #expect(!isUnlocked && model.shareOut.step == nil && !isAnythingOnDisk)
    }

    @Test func lockByHandEndsPreparation() async throws {
        let (preparing, report) = try await startSharing()
        await send(.downloading(0.5), with: report)
        guard case .unlocked(let browser) = model.phase else { throw WrongPhase() }
        browser.lock()
        #expect(!isUnlocked && model.shareOut.step == nil && !isAnythingOnDisk)
        await send(.downloading(0.7), with: report)
        release.yield()
        await preparing.value
        #expect(!isUnlocked && model.shareOut.step == nil && model.shareOut.problem == nil && !isAnythingOnDisk)
    }

    /// In the background only the delay counts, whatever the preparation does.
    @Test func progressDoesNotExtendDelayInBackground() async throws {
        background.minutes = 5
        let (preparing, report) = try await startSharing()
        background.sceneChanged(to: .background)
        clock.now += .seconds(299)
        await send(.writing(0.5), with: report)
        #expect(isUnlocked && !autoLock.isWaiting)
        clock.now += .seconds(1)
        await send(.writing(0.7), with: report)
        background.sceneChanged(to: .inactive)
        #expect(!isUnlocked && !isAnythingOnDisk)
        release.yield()
        await preparing.value
        #expect(!autoLock.isWaiting)
    }
}
