import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// The limits end only when a test says so.
@MainActor private final class FakeLimits {
    private(set) var running: [Duration] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func wait(_ limit: Duration) async {
        running.append(limit)
        await withCheckedContinuation { waiting.append($0) }
    }

    func waitUntilStarted(_ count: Int) async {
        while running.count < count, !Task.isCancelled { await Task.yield() }
    }

    func end() {
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func endFirst() { waiting.removeFirst().resume() }
}

@MainActor private final class FakeTime: BackgroundTime {
    let remaining = Duration.seconds(30)
    private(set) var isHeld = false
    private(set) var expire: @MainActor () -> Void = {}

    func begin(onExpiration: @escaping @MainActor () -> Void) {
        #expect(!isHeld)
        isHeld = true
        expire = onExpiration
    }

    func end() {
        #expect(isHeld)
        isHeld = false
    }
}

/// Sharing files to other apps on iPhone and iPad, with made-up files.
@MainActor @Suite(.timeLimit(.minutes(1))) final class ShareOutTests {
    private let service = InMemoryVaultService(password: "made-up password")
    private let hooked: HookedVault
    private let folder = FileManager.default.testDirectory.appending(path: "\(UUID().uuidString)/SharedOut")
    private let limits = FakeLimits()
    private let time = FakeTime()
    private let shareOut: ShareOut
    private let content = Data(repeating: 7, count: 100)

    init() async throws {
        try FileManager.default.createDirectory(
            at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
        hooked = HookedVault(service)
        shareOut = ShareOut(service: hooked, copies: Self.copies(in: folder)) { [limits] in
            await limits.wait($0)
        }
        shareOut.backgroundTime = time
        try await service.unlock(password: "made-up password")
    }

    deinit { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }

    /// These files can be written also while the screen of the Mac is locked.
    private static func copies(
        in folder: URL, freeBytes: (@Sendable () -> Int64?)? = nil
    ) -> ReadableCopies {
        ReadableCopies(folder: folder, protection: .completeUntilFirstUserAuthentication, freeBytes: freeBytes)
    }

    private var isAnythingOnDisk: Bool { FileManager.default.fileExists(atPath: folder.path) }

    private var sheet: ShareOut.Sheet? {
        if case .sheet(let sheet) = shareOut.step { sheet } else { nil }
    }

    private func addFile(_ name: String = "a.txt", into parent: FileID? = nil) async throws -> CatalogEntry {
        try await service.addFile(named: name, content: content, into: parent)
    }

    /// Up to the open share sheet.
    private func openSheet() async throws -> ShareOut.Sheet {
        await shareOut.confirm([try await addFile()])?.value
        return try #require(sheet)
    }

    private func waitUntilDeleted(_ url: URL) async {
        while FileManager.default.fileExists(atPath: url.path), !Task.isCancelled { await Task.yield() }
    }

    /// Starts sharing and returns once the file is being written; it goes on after the returned continuation ends.
    private func startWriting() async throws -> (Task<Void, Never>, AsyncStream<Void>.Continuation) {
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        await hooked.setDuringExport { [content] _, target, _ in
            try? content.prefix(10).write(to: target)
            start.finish()
            for await _ in released {}
        }
        let task = try #require(shareOut.confirm([try await addFile()]))
        for await _ in started {}
        #expect(isAnythingOnDisk)
        return (task, release)
    }

    // MARK: Preparing

    @Test func nothingIsWrittenBeforeConfirmation() async throws {
        let file = try await addFile()
        shareOut.ask([file])
        guard case .asking(let asked) = shareOut.step else { return #expect(Bool(false)) }
        #expect(asked == [file] && !isAnythingOnDisk)
        shareOut.cancelAsking()
        #expect(shareOut.step == nil && !isAnythingOnDisk)

        let photos = try await service.createFolder(named: "Photos", in: nil)
        for entries in [[], [photos], [file, photos]] {
            shareOut.ask(entries)
            #expect(shareOut.step == nil)
        }
    }

    /// Whether files that are unreadable while the screen is locked can be written now.
    private nonisolated static var isScreenUnlocked: Bool {
        let files = FileManager.default
        let folder = files.testDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: folder) }
        try? files.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        // It inherits the protection of the folder.
        return files.createFile(atPath: folder.appending(path: "a").path, contents: nil)
    }

    @Test func appUsesStrongestProtection() {
        #expect(ReadableCopies.standard.protection == .complete)
    }

    @Test(.enabled(if: isScreenUnlocked)) func copiesAreProtectedBeforeFirstByte() async throws {
        let protected = Protected()
        await hooked.setDuringExport { [folder] _, target, _ in
            // The file, its folder, the folder of this sharing and the one of all.
            var urls = [target]
            while let last = urls.last, last.path != folder.path { urls.append(last.deletingLastPathComponent()) }
            await protected.check(urls)
        }
        let shareOut = ShareOut(service: hooked, copies: ReadableCopies(folder: folder))
        await shareOut.confirm([try await addFile()])?.value
        guard case .sheet(let sheet) = shareOut.step else { return #expect(Bool(false)) }
        let file = sheet.files[0]
        #expect(await protected.count == 4)
        #expect(try Data(contentsOf: file) == content)
        // The writing did not replace the file.
        await protected.check([file])
    }

    private actor Protected {
        var count = 0

        func check(_ urls: [URL]) {
            for url in urls {
                count += 1
                let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
                #expect(attributes?[.protectionKey] as? FileProtectionType == .complete)
                if count == 1 { #expect(attributes?[.size] as? Int == 0) }
                let values = try? URL(filePath: url.path).resourceValues(forKeys: [.isExcludedFromBackupKey])
                #expect(values?.isExcludedFromBackup == true)
            }
        }
    }

    @Test func filesWithEqualNamesKeepThem() async throws {
        let photos = try await service.createFolder(named: "Photos", in: nil)
        let entries = [try await addFile(), try await addFile(into: photos.id), try await addFile("b.txt")]
        await shareOut.confirm(entries)?.value
        let files = try #require(sheet).files
        #expect(files.map(\.lastPathComponent) == ["a.txt", "a.txt", "b.txt"])
        #expect(Set(files).count == 3)
        for file in files { #expect(try Data(contentsOf: file) == content) }
    }

    @Test func progressIsShown() async throws {
        let (reported, report) = AsyncStream.makeStream(of: Void.self)
        await hooked.setDuringExport { _, _, progress in
            progress(.downloading(0.5))
            for await _ in reported {}
        }
        let task = shareOut.confirm([try await addFile(), try await addFile("b.txt")])
        var shown: ShareOut.Preparation?
        while shown?.step != .downloading(0.5), !Task.isCancelled {
            await Task.yield()
            if case .preparing(let preparation) = shareOut.step { shown = preparation }
        }
        #expect(shown?.number == 1 && shown?.total == 2)
        report.finish()
        await task?.value
        #expect(sheet?.files.count == 2)
    }

    @Test func cancellationDeletesAtOnce() async throws {
        let (task, release) = try await startWriting()
        shareOut.cancelPreparation()
        #expect(shareOut.step == nil && !isAnythingOnDisk)
        release.finish()
        await task.value
        #expect(shareOut.step == nil && shareOut.problem == nil && !isAnythingOnDisk)
    }

    @Test func failureDeletesAndSaysWhy() async throws {
        await service.setFailure(.contentDamaged(chunk: 1), for: .export)
        await shareOut.confirm([try await addFile()])?.value
        #expect(shareOut.step == nil && shareOut.problem == .contentDamaged(chunk: 1) && !isAnythingOnDisk)
    }

    /// Content that is only in iCloud is downloaded first, so it needs the space twice.
    @Test(arguments: [(ItemState.onDevice, Int64(100)), (.inCloudOnly, 200)])
    func lowSpaceIsFoundBeforehand(state: ItemState, needed: Int64) async throws {
        let file = try await addFile()
        await service.setState(state, of: file.id)
        for (free, isEnough) in [(needed - 1, false), (needed, true)] {
            let model = ShareOut(service: hooked, copies: Self.copies(in: folder) { free })
            let wasAsked = Flag()
            await hooked.setDuringExport { _, _, _ in await wasAsked.set() }
            await model.confirm([file])?.value
            #expect(await wasAsked.isSet == isEnough)
            #expect((model.problem == .diskFull) == !isEnough)
        }
    }

    private actor Flag {
        var isSet = false
        func set() { isSet = true }
    }

    // MARK: The end of sharing

    @Test func closedSheetDeletesAtOnce() async throws {
        let sheet = try await openSheet()
        var isClosed = false
        shareOut.closeSheet = { _ in isClosed = true }
        shareOut.didFinish(sheet.id, isCompleted: false)
        #expect(shareOut.step == nil && isClosed && !isAnythingOnDisk)
    }

    @Test func completedSharingLeavesShortTime() async throws {
        let sheet = try await openSheet()
        shareOut.didHandOver(sheet.id)
        shareOut.didFinish(sheet.id, isCompleted: true)
        #expect(shareOut.step == nil && isAnythingOnDisk)
        await limits.waitUntilStarted(1)
        // A lock does not make it longer.
        shareOut.vaultDidLock()
        #expect(isAnythingOnDisk && limits.running == [ShareOut.completionLimit])
        limits.end()
        await waitUntilDeleted(folder)
    }

    @Test func nextSharingDoesNotLoseItsFiles() async throws {
        let first = try await openSheet()
        shareOut.didFinish(first.id, isCompleted: true)
        await limits.waitUntilStarted(1)
        let second = try await openSheet()
        limits.end()
        await waitUntilDeleted(first.files[0])
        #expect(FileManager.default.fileExists(atPath: second.files[0].path))
        #expect(sheet == second)
        shareOut.didFinish(second.id, isCompleted: false)
        #expect(!isAnythingOnDisk)
    }

    // MARK: Lock and background

    @Test func lockWhileWritingDeletesAtOnce() async throws {
        let (task, release) = try await startWriting()
        await service.lock()
        shareOut.vaultDidLock()
        #expect(shareOut.step == nil && !isAnythingOnDisk)
        release.finish()
        await task.value
        #expect(shareOut.step == nil && shareOut.problem == nil && !isAnythingOnDisk)
    }

    @Test func lockBeforeChoiceOfServiceDeletesAtOnce() async throws {
        _ = try await openSheet()
        var isClosed = false
        shareOut.closeSheet = { _ in isClosed = true }
        shareOut.vaultDidLock()
        #expect(shareOut.step == nil && isClosed && !isAnythingOnDisk && limits.running.isEmpty)
    }

    @Test func lockDoesNotCutOffTransferButLimitsIt() async throws {
        let sheet = try await openSheet()
        shareOut.didHandOver(sheet.id)
        shareOut.vaultDidLock()
        #expect(shareOut.step == nil && isAnythingOnDisk)
        await limits.waitUntilStarted(1)
        shareOut.vaultDidLock()
        #expect(limits.running == [ShareOut.lockLimit])
        limits.end()
        await waitUntilDeleted(folder)
    }

    @Test func completionDoesNotProlongLimitAfterLock() async throws {
        let sheet = try await openSheet()
        shareOut.didHandOver(sheet.id)
        shareOut.vaultDidLock()
        await limits.waitUntilStarted(1)
        shareOut.didFinish(sheet.id, isCompleted: true)
        await limits.waitUntilStarted(2)
        #expect(limits.running == [ShareOut.lockLimit, ShareOut.completionLimit] && isAnythingOnDisk)
        limits.endFirst()
        await waitUntilDeleted(folder)
        #expect(!isAnythingOnDisk)
        limits.end()
    }

    @Test func transferInBackgroundKeepsSheetUntilReturn() async throws {
        let sheet = try await openSheet()
        shareOut.didHandOver(sheet.id)
        var isClosed = false
        shareOut.closeSheet = { _ in isClosed = true }
        shareOut.sceneChanged(to: .background)
        shareOut.vaultDidLock()
        #expect(time.isHeld && !isClosed && isAnythingOnDisk)
        shareOut.sceneChanged(to: .inactive)
        #expect(!time.isHeld && isClosed && shareOut.step == nil && isAnythingOnDisk)
        shareOut.didFinish(sheet.id, isCompleted: false)
        #expect(!isAnythingOnDisk)
    }

    @Test func nothingStaysWhenAppIsSuspended() async throws {
        let first = try await openSheet()
        shareOut.didFinish(first.id, isCompleted: true)
        let (task, release) = try await startWriting()
        shareOut.sceneChanged(to: .background)
        #expect(time.isHeld)
        time.expire()
        #expect(!time.isHeld && !isAnythingOnDisk && shareOut.step == nil && shareOut.problem == .exportFailed)
        release.finish()
        await task.value
        #expect(!isAnythingOnDisk)
        shareOut.sceneChanged(to: .active)
        #expect(!time.isHeld)
    }

    @Test func lockOfAppReachesSharing() async throws {
        let model = AppModel(
            service: hooked, sharingSource: SharingStub(), clipboard: RecoveryKeyClipboard(),
            copies: Self.copies(in: folder))
        await model.shareOut.confirm([try await addFile()])?.value
        #expect(isAnythingOnDisk)
        await model.lock()
        #expect(model.shareOut.step == nil && !isAnythingOnDisk)
    }

    @Test func leftoversAreDeletedAtLaunch() async throws {
        let sheet = try await openSheet()
        Self.copies(in: folder).removeAll()
        #expect(!isAnythingOnDisk && !FileManager.default.fileExists(atPath: sheet.files[0].path))
    }
}
