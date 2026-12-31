import Foundation
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// A running import and the lock: its progress holds off the lock for inactivity, and every lock ends it.
@MainActor @Suite(.timeLimit(.minutes(1))) final class ImportLockTests {
    private struct WrongPhase: Error {}
    @MainActor private final class Clock { var now = ContinuousClock.now }
    private typealias Report = @Sendable (ImportStep) -> Void

    private static let password = "made-up password"

    private let directory = FileManager.default.testDirectory.appending(path: UUID().uuidString)
    private let service = InMemoryVaultService(password: ImportLockTests.password)
    private let hooked: HookedVault
    private let sharing = SharingStub()
    private let clock = Clock()
    private let model: AppModel
    private let autoLock: AutoLock
    private let background: BackgroundLock
    /// Gets the way to report progress when the held file starts.
    private let started: AsyncStream<Report>
    private let start: AsyncStream<Report>.Continuation
    private let released: AsyncStream<Void>
    private let release: AsyncStream<Void>.Continuation

    init() async throws {
        (started, start) = AsyncStream.makeStream(of: Report.self)
        (released, release) = AsyncStream.makeStream(of: Void.self)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let defaults = MemoryDefaults()
        hooked = HookedVault(service)
        let model = AppModel(service: hooked, sharingSource: sharing)
        self.model = model
        // The timers never end during a test.
        autoLock = AutoLock(
            defaults: defaults, minute: .seconds(60), now: { [clock] in clock.now },
            onExpire: { model.beginLocking() })
        background = BackgroundLock(
            model: model, defaults: defaults, minute: .seconds(60), now: { [clock] in clock.now })
        model.autoLock = autoLock
        await model.start()
        _ = try await unlock()
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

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

    /// An app is a folder, which cannot be imported.
    private func makeFiles(_ names: String...) throws -> [URL] {
        try names.map { name in
            let url = directory.appending(path: name)
            if name.hasSuffix(".app") {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            } else {
                try Data(repeating: 7, count: 100).write(to: url)
            }
            return url
        }
    }

    /// Returns when the file with the number `held` is being imported. It goes on only after `release`, whether it is
    /// cancelled or not.
    private func startImport(
        _ files: [URL], held: Int
    ) async throws -> (importing: Task<Void, Never>, report: Report) {
        await hooked.setDuringImport { [start, released] number, report in
            guard number == held else { return }
            start.yield(report)
            await Task { for await _ in released { break } }.value
        }
        let browser = try browser()
        let importing = Task { await browser.importFiles(files, into: nil) }
        for await report in started { return (importing, report) }
        throw WrongPhase()
    }

    /// Reports come to the browser through the main actor, in any order; this waits for one.
    private func send(_ step: ImportStep, with report: Report) async {
        report(step)
        for _ in 0..<50 { await Task.yield() }
    }

    // MARK: Inactivity

    @Test func progressHoldsOffLockAndEndStartsWholeTime() async throws {
        let (importing, report) = try await startImport(try makeFiles("a.txt"), held: 1)
        // Much longer than the limit of 5 minutes, first the download and then the sealing.
        for part in 1...5 {
            clock.now += .seconds(299)
            await send(.downloading(Double(part) / 5), with: report)
        }
        for part in 1...5 {
            clock.now += .seconds(299)
            await send(.encrypting(Double(part) / 5), with: report)
        }
        #expect(isUnlocked && !autoLock.expireIfIdle())
        clock.now += .seconds(299)
        release.yield()
        await importing.value
        #expect(try browser().importOutcome?.originals.count == 1)
        clock.now += .seconds(299)
        #expect(!autoLock.expireIfIdle())
        clock.now += .seconds(1)
        #expect(autoLock.expireIfIdle())
        #expect(!isUnlocked)
    }

    @Test(arguments: [ImportStep.downloading(nil), .downloading(0.4), .downloading(0.2), .encrypting(0.5)])
    func importThatStandsStillDoesNotHoldOffLock(repeated: ImportStep) async throws {
        let (importing, report) = try await startImport(try makeFiles("a.txt", "b.txt"), held: 1)
        await send(.downloading(0.4), with: report)
        if case .encrypting = repeated { await send(repeated, with: report) }
        // The same report again, a late one, or one that says nothing is no progress.
        clock.now += .seconds(200)
        await send(repeated, with: report)
        clock.now += .seconds(99)
        #expect(!autoLock.expireIfIdle())
        clock.now += .seconds(1)
        #expect(autoLock.expireIfIdle())
        #expect(!isUnlocked)
        release.yield()
        await importing.value
        #expect(model.unreportedFileCount == 2)
    }

    /// The start of the sealing says only that the file is on the device. That is progress only after a download.
    @Test(arguments: [false, true]) func startOfSealingIsProgressOnlyAfterDownload(isDownloaded: Bool) async throws {
        let (importing, report) = try await startImport(try makeFiles("a.txt"), held: 1)
        if isDownloaded { await send(.downloading(nil), with: report) }
        clock.now += .seconds(200)
        await send(.encrypting(0), with: report)
        clock.now += .seconds(100)
        #expect(autoLock.expireIfIdle() != isDownloaded)
        #expect(isUnlocked == isDownloaded)
        release.yield()
        await importing.value
    }

    /// The timer can be late; progress after the limit must not give the vault more time.
    @Test func progressAfterLimitLocks() async throws {
        let (importing, report) = try await startImport(try makeFiles("a.txt"), held: 1)
        clock.now += .seconds(300)
        await send(.encrypting(0.5), with: report)
        #expect(!isUnlocked)
        release.yield()
        await importing.value
        #expect(model.unreportedFileCount == 1)
    }

    /// Every imported file is progress, also an empty one, but a file that failed is not.
    @Test(arguments: [("b.txt", true), ("b.app", false)])
    func finishedFileIsProgress(name: String, isImported: Bool) async throws {
        let (importing, _) = try await startImport(try makeFiles("a.txt", name, "c.txt"), held: 1)
        await hooked.setDuringImport { [clock, start, released] number, report in
            await MainActor.run { clock.now += .seconds(number == 2 ? 200 : 100) }
            guard number == 3 else { return }
            start.yield(report)
            await Task { for await _ in released { break } }.value
        }
        release.yield()
        for await _ in started { break }
        // 100 seconds since the second file ended, 300 since the first one.
        #expect(autoLock.expireIfIdle() != isImported)
        #expect(isUnlocked == isImported)
        release.yield()
        await importing.value
    }

    /// In the background only the delay counts, whatever the import does.
    @Test func progressDoesNotExtendDelayInBackground() async throws {
        background.minutes = 5
        let (importing, report) = try await startImport(try makeFiles("a.txt"), held: 1)
        background.sceneChanged(to: .background)
        clock.now += .seconds(299)
        await send(.encrypting(0.5), with: report)
        #expect(isUnlocked && !autoLock.isWaiting)
        clock.now += .seconds(1)
        await send(.encrypting(0.7), with: report)
        background.sceneChanged(to: .inactive)
        #expect(!isUnlocked)
        release.yield()
        await importing.value
        #expect(model.unreportedFileCount == 1 && !autoLock.isWaiting)
    }

    // MARK: Lock

    enum Reason: CaseIterable { case button, screenOrSleep, sharing, background, device, inactivity, service }

    private func lock(for reason: Reason) async throws {
        switch reason {
        case .button: try browser().lock()
        case .screenOrSleep: await model.beginLocking().value
        case .sharing: sharing.set(screen: .shared(target: nil))
        case .background: await background.sceneChanged(to: .background)?.value
        case .device: await background.deviceDidLock().value
        case .inactivity:
            clock.now += .seconds(300)
            #expect(autoLock.expireIfIdle())
        // The browser finds out only from the error of the import.
        case .service: await service.lock()
        }
    }

    @Test(arguments: Reason.allCases) func everyLockEndsImportAndNumberIsReported(reason: Reason) async throws {
        let files = try makeFiles("1.txt", "2.app", "3.txt", "4.txt", "5.txt")
        weak var locked: VaultBrowser?
        do {
            let browser = try browser()
            locked = browser
            let (importing, _) = try await startImport(files, held: 3)
            try await lock(for: reason)
            release.yield()
            await importing.value
            #expect(browser.isLocked && !isUnlocked)
            #expect(browser.importQueue.isEmpty && browser.importProgress == nil && browser.importOutcome == nil)
        }
        // Everything except the first file; the second one is a folder.
        #expect(model.unreportedFileCount == 4)
        // The names are gone with everything that could hold them.
        for _ in 0..<200 where locked != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(locked == nil)

        if reason == .sharing { sharing.set(screen: .notShared) }
        if reason == .background { background.sceneChanged(to: .active) }
        let next = try await unlock()
        #expect(next.notImportedCount == 4 && model.unreportedFileCount == 0)
        await next.reload()
        #expect(next.items.map(\.name) == ["1.txt"])
    }

    /// The user knows about the files they have cancelled, but not about those added after that.
    @Test(arguments: [false, true]) func cancelledFilesAreNotReported(addsMore: Bool) async throws {
        let browser = try browser()
        let (importing, _) = try await startImport(try makeFiles("1.txt", "2.txt", "3.txt"), held: 2)
        browser.cancelImport()
        if addsMore { await browser.importFiles(try makeFiles("4.txt", "5.txt"), into: nil) }
        await model.lock()
        release.yield()
        await importing.value
        #expect(model.unreportedFileCount == (addsMore ? 2 : 0))
    }

    /// The import had ended, but nobody has confirmed its result before the lock.
    @Test func unconfirmedResultsAreReportedAsOneNumber() async throws {
        weak var locked: VaultBrowser?
        do {
            let browser = try browser()
            locked = browser
            await browser.importFiles(try makeFiles("1.txt", "2.app", "3.app"), into: nil)
            await browser.importFiles(try makeFiles("4.app"), into: nil)
            #expect(browser.importOutcome?.failures.count == 3)
            clock.now += .seconds(300)
            #expect(autoLock.expireIfIdle())
            #expect(browser.importOutcome == nil)
        }
        #expect(model.unreportedFileCount == 3)
        // The names are gone with everything that could hold them.
        for _ in 0..<200 where locked != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(locked == nil)

        // Another import and lock before the user has confirmed the number.
        let next = try await unlock()
        #expect(next.notImportedCount == 3 && next.importOutcome == nil)
        await next.importFiles(try makeFiles("5.app"), into: nil)
        await model.lock()
        let last = try await unlock()
        #expect(last.notImportedCount == 4)
        last.notImportedCount = 0
        await model.lock()
        #expect(try await unlock().notImportedCount == 0)
    }

    @Test func confirmedResultIsNotReportedAgain() async throws {
        let browser = try browser()
        await browser.importFiles(try makeFiles("1.txt", "2.app"), into: nil)
        browser.keepOriginals()
        // Only the result that came after the confirmation.
        await browser.importFiles(try makeFiles("3.app"), into: nil)
        await model.lock()
        #expect(try await unlock().notImportedCount == 1)
    }

    @Test func importWithoutFailuresIsNotReported() async throws {
        await (try browser()).importFiles(try makeFiles("1.txt", "2.txt"), into: nil)
        #expect(try browser().importOutcome?.originals.count == 2)
        await model.lock()
        #expect(try await unlock().notImportedCount == 0)
    }

    /// The user has cancelled the rest, but has not seen that a file before it failed.
    @Test func failureBeforeCancelledFileIsReported() async throws {
        let (importing, _) = try await startImport(try makeFiles("1.app", "2.txt", "3.txt"), held: 2)
        try browser().cancelImport()
        await model.lock()
        release.yield()
        await importing.value
        #expect(model.unreportedFileCount == 1)
    }
}
