import Foundation
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// The time of the system and the clock in one: it goes only when a test says so.
@MainActor private final class FakeBackgroundTime: BackgroundTime {
    var remaining = Duration.seconds(30)
    var isRefused = false
    private(set) var isHeld = false
    private(set) var requestCount = 0
    private(set) var expire: @MainActor () -> Void = {}
    private var waiting: [(until: Duration, continuation: CheckedContinuation<Void, Never>)] = []

    func begin(onExpiration: @escaping @MainActor () -> Void) {
        #expect(!isHeld)
        isHeld = true
        requestCount += 1
        expire = onExpiration
        if isRefused { onExpiration() }
    }

    func end() {
        #expect(isHeld)
        isHeld = false
        // As the cancelled sleep of the real clock.
        for sleeper in waiting { sleeper.continuation.resume() }
        waiting = []
    }

    func wait(_ duration: Duration) async {
        guard isHeld else { return }
        await withCheckedContinuation { waiting.append((remaining - duration, $0)) }
    }

    /// Lets the time go second by second, and everything that waits for it act.
    func pass(seconds: Int) async {
        for _ in 0..<seconds {
            await settle()
            remaining -= .seconds(1)
            let due = waiting.filter { $0.until >= remaining }
            waiting.removeAll { $0.until >= remaining }
            for sleeper in due { sleeper.continuation.resume() }
        }
        await settle()
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

/// An import that is running when the app goes to the background on iPhone and iPad.
@MainActor @Suite(.timeLimit(.minutes(1))) final class BackgroundImportTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let service = InMemoryVaultService(password: "made-up password")
    private let time = FakeBackgroundTime()
    private let backgroundImport: BackgroundImport
    private let hooked: HookedVault
    private let model: AppModel
    private let files: [URL]
    private let started: AsyncStream<Void>
    private let release: AsyncStream<Void>.Continuation

    init() async throws {
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        (self.started, self.release) = (started, release)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        files = ["1.txt", "2.txt", "3.txt"].map { [directory] in directory.appending(path: $0) }
        for file in files { try Data(repeating: 7, count: 100).write(to: file) }
        hooked = HookedVault(service)
        model = AppModel(service: hooked)
        backgroundImport = BackgroundImport(
            time: time, expirationLimit: .seconds(10), wait: { [time] in await time.wait($0) })
        model.backgroundImport = backgroundImport
        // The second file stops in the middle, whether it is cancelled or not, until the test lets it go on.
        await hooked.setBeforeImport { number in
            guard number == 2 else { return }
            start.yield()
            await Task { for await _ in released { break } }.value
        }
        await model.start()
        guard case .locked(let unlock) = model.phase else { return }
        unlock.password = "made-up password"
        await unlock.submit()
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func browser() throws -> VaultBrowser {
        guard case .unlocked(let browser) = model.phase else { throw VaultError.locked }
        return browser
    }

    private func usesNoFile(_ browser: VaultBrowser) -> Bool {
        browser.filesInUse.wait(timeout: .now()) == .success
    }

    /// Returns while the second file is being imported.
    private func startImport(_ browser: VaultBrowser) async -> Task<Void, Never> {
        let importing = Task { [files] in await browser.importFiles(files, into: nil) }
        for await _ in started { break }
        return importing
    }

    @Test func importFinishesInTime() async throws {
        let browser = try browser()
        let importing = await startImport(browser)
        #expect(time.requestCount == 0)
        backgroundImport.sceneChanged(to: .inactive)
        #expect(!time.isHeld)
        backgroundImport.sceneChanged(to: .background)
        #expect(time.isHeld)
        await time.pass(seconds: 24)
        release.yield()
        await importing.value
        #expect(!time.isHeld && time.requestCount == 1)
        #expect(browser.importOutcome?.originals.count == 3 && browser.importOutcome?.failures.isEmpty == true)
    }

    enum End: CaseIterable { case estimate, expiration }

    @Test(arguments: End.allCases) func importStopsWhenTimeRunsOut(end: End) async throws {
        let browser = try browser()
        let importing = await startImport(browser)
        backgroundImport.sceneChanged(to: .background)
        switch end {
        case .estimate:
            await time.pass(seconds: 25)
            #expect(browser.isImportInterrupted)
            // The file is still open, so the app must not be suspended yet.
            #expect(time.isHeld)
            release.yield()
        case .expiration:
            // The estimate was wrong. When the handler returns, the app may be suspended.
            release.yield()
            time.expire()
            #expect(browser.isImportInterrupted && !time.isHeld)
            #expect(usesNoFile(browser))
        }
        await importing.value
        #expect(!time.isHeld && time.requestCount == 1)

        backgroundImport.sceneChanged(to: .active)
        #expect(browser.items.map(\.name) == ["1.txt"])
        let outcome = try #require(browser.importOutcome)
        #expect(outcome.originals.map(\.url) == [files[0]])
        #expect(outcome.failures.map(\.fileName) == ["2.txt", "3.txt"])
        #expect(outcome.failures.allSatisfy { $0.error == .importInterrupted })
        // The next import is not affected.
        browser.keepOriginals()
        await browser.importFiles([files[1]], into: nil)
        #expect(browser.importOutcome?.originals.count == 1 && browser.importOutcome?.failures.isEmpty == true)
    }

    /// The system ends an app that keeps the time, so a file that cannot be let go of must not hold the handler.
    @Test func expirationDoesNotWaitForever() async throws {
        let time = FakeBackgroundTime()
        let backgroundImport = BackgroundImport(
            time: time, expirationLimit: .milliseconds(50), wait: { await time.wait($0) })
        let browser = try browser()
        browser.backgroundImport = backgroundImport
        let importing = await startImport(browser)
        backgroundImport.sceneChanged(to: .background)
        time.expire()
        #expect(!time.isHeld)
        release.yield()
        await importing.value
        #expect(browser.importOutcome?.failures.map(\.fileName) == ["2.txt", "3.txt"])
        // Nothing more may start before the return.
        browser.keepOriginals()
        await browser.importFiles([files[1]], into: nil)
        #expect(browser.importOutcome?.failures.map(\.error) == [.importInterrupted])
        #expect(!time.isHeld && time.requestCount == 1)
        browser.keepOriginals()
        backgroundImport.sceneChanged(to: .active)
        await browser.importFiles([files[1]], into: nil)
        #expect(browser.importOutcome?.originals.count == 1)
    }

    @Test func returnBeforeEndLetsImportContinue() async throws {
        let browser = try browser()
        let importing = await startImport(browser)
        backgroundImport.sceneChanged(to: .background)
        await time.pass(seconds: 10)
        backgroundImport.sceneChanged(to: .inactive)
        #expect(!time.isHeld)
        // Too late.
        time.expire()
        await time.pass(seconds: 60)
        // The next stay in the background gets its own time.
        time.remaining = .seconds(30)
        backgroundImport.sceneChanged(to: .background)
        #expect(time.isHeld && time.requestCount == 2)
        await time.pass(seconds: 10)
        backgroundImport.sceneChanged(to: .active)
        release.yield()
        await importing.value
        #expect(!time.isHeld && !browser.isImportInterrupted)
        #expect(browser.importOutcome?.originals.count == 3 && browser.importOutcome?.failures.isEmpty == true)
    }

    /// The import ends as before, but the app may be suspended only when it has let go of the file.
    @Test func lockEndsImportAndKeepsTimeUntilThen() async throws {
        let browser = try browser()
        let importing = await startImport(browser)
        backgroundImport.sceneChanged(to: .background)
        await model.beginLocking().value
        #expect(browser.isLocked && time.isHeld)
        await time.pass(seconds: 25)
        #expect(!browser.isImportInterrupted)
        release.yield()
        await importing.value
        #expect(!time.isHeld && browser.importOutcome == nil && browser.importProgress == nil)
        try await service.unlock(password: "made-up password")
        #expect(try await service.children(of: nil).map(\.name) == ["1.txt"])
    }

    private func unlock() async throws -> VaultBrowser {
        guard case .locked(let unlock) = model.phase else { throw VaultError.storage(code: -1) }
        unlock.password = "made-up password"
        await unlock.submit()
        return try browser()
    }

    /// While the vault is locked, only the number of the files is known.
    @Test(arguments: [true, false]) func stoppedImportIsReportedAfterLock(endsBeforeLock: Bool) async throws {
        weak var locked: VaultBrowser?
        do {
            let browser = try browser()
            locked = browser
            let importing = await startImport(browser)
            backgroundImport.sceneChanged(to: .background)
            await time.pass(seconds: 25)
            #expect(browser.isImportInterrupted)
            if endsBeforeLock {
                release.yield()
                await importing.value
                #expect(browser.importOutcome?.failures.count == 2)
            }
            await model.beginLocking().value
            #expect(browser.importOutcome == nil && browser.importQueue.isEmpty && browser.importProgress == nil)
            release.yield()
            await importing.value
        }
        #expect(model.unreportedFileCount == 2)
        // The names are gone with everything that could hold them.
        for _ in 0..<200 where locked != nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(locked == nil)

        backgroundImport.sceneChanged(to: .active)
        let next = try await unlock()
        #expect(next.notImportedCount == 2 && next.importOutcome == nil)
        #expect(model.unreportedFileCount == 0)
        // Another error must not replace the message.
        await service.setFailure(.storage(code: 5), for: .children)
        await next.reload()
        #expect(next.problem == .vault(.storage(code: 5)) && next.notImportedCount == 2)
        await service.setFailure(nil, for: .children)
        // Another lock before the user has confirmed the message.
        await model.lock()
        let last = try await unlock()
        #expect(last.notImportedCount == 2)
        last.notImportedCount = 0
        await model.lock()
        #expect(try await unlock().notImportedCount == 0)
    }

    /// Only an import that stopped in the background is reported; one that a lock ended is not, as before.
    @Test func otherImportsAreNotReportedAfterLock() async throws {
        let importing = await startImport(try browser())
        await model.beginLocking().value
        release.yield()
        await importing.value
        #expect(model.unreportedFileCount == 0)
        let browser = try await unlock()
        #expect(browser.notImportedCount == 0)
        let missing = directory.appending(path: "missing.txt")
        await browser.importFiles([missing], into: nil)
        #expect(browser.importOutcome?.failures.count == 1)
        await model.lock()
        #expect(try await unlock().notImportedCount == 0)
    }

    @Test(arguments: [false, true]) func importStartedInBackgroundNeedsTimeToo(isRefused: Bool) async throws {
        let browser = try browser()
        backgroundImport.sceneChanged(to: .background)
        #expect(time.requestCount == 0)
        time.isRefused = isRefused
        await browser.importFiles([files[0]], into: nil)
        #expect(time.requestCount == 1 && !time.isHeld)
        #expect(browser.importOutcome?.originals.count == (isRefused ? 0 : 1))
        #expect(browser.importOutcome?.failures.map(\.error) == (isRefused ? [.importInterrupted] : []))
    }

    @Test func importCancelledByUserIsNotReported() async throws {
        let browser = try browser()
        let importing = await startImport(browser)
        browser.cancelImport()
        backgroundImport.sceneChanged(to: .background)
        release.yield()
        time.expire()
        await importing.value
        #expect(browser.importOutcome?.originals.count == 1 && browser.importOutcome?.failures.isEmpty == true)
    }
}
