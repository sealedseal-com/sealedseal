import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

@MainActor @Suite final class VaultBrowserImportTests {
    private let service = InMemoryVaultService()
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var locks = 0
    /// Moving to the Trash is replaced by a move to this folder, so that tests leave the real Trash alone.
    private var fakeTrash: URL { directory.appending(path: "trash") }

    init() throws {
        try FileManager.default.createDirectory(at: fakeTrash, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func makeBrowser() async throws -> VaultBrowser {
        _ = try await service.createVault(password: "made-up password")
        let trash = fakeTrash
        let browser = VaultBrowser(
            service: service,
            trashOriginal: {
                try FileManager.default.moveItem(at: $0, to: trash.appending(path: $0.lastPathComponent))
            },
            onOpenFile: { _ in }, onLocked: { [unowned self] in locks += 1 })
        await browser.reload()
        return browser
    }

    private func makeFile(_ name: String, size: Int = 100) throws -> URL {
        let url = directory.appending(path: name)
        try Data(repeating: 7, count: size).write(to: url)
        return url
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }

    @Test func mixedImportKeepsGoingAndNamesFailures() async throws {
        let browser = try await makeBrowser()
        let files = try ["a.pdf", "notes.docx", "b.txt"].map { try makeFile($0) }
        let missing = directory.appending(path: "missing.jpg")
        await browser.importFiles(files + [missing], into: nil)

        #expect(browser.items.map(\.name) == ["a.pdf", "b.txt"])
        #expect(browser.importProgress == nil)
        let outcome = try #require(browser.importOutcome)
        #expect(outcome.originals.map(\.url.lastPathComponent) == ["a.pdf", "b.txt"])
        #expect(outcome.failures.map(\.fileName) == ["notes.docx", "missing.jpg"])
        #expect(outcome.failures.map(\.error) == [.unsupportedType, .sourceUnreadable])
    }

    @Test func originalsStayUnlessUserDecidesOtherwise() async throws {
        let browser = try await makeBrowser()
        let file = try makeFile("a.pdf")
        await browser.importFiles([file], into: nil)
        #expect(exists(file))
        browser.keepOriginals()
        #expect(browser.importOutcome == nil && exists(file))
    }

    @Test func onlyImportedAndUnchangedOriginalsAreTrashed() async throws {
        let browser = try await makeBrowser()
        let imported = try makeFile("a.pdf")
        let changed = try makeFile("b.pdf")
        let refused = try makeFile("c.docx")
        await browser.importFiles([imported, changed, refused], into: nil)
        try Data(repeating: 8, count: 200).write(to: changed)
        await browser.moveOriginalsToTrash()

        #expect(!exists(imported) && exists(fakeTrash.appending(path: "a.pdf")))
        #expect(exists(changed) && exists(refused))
        #expect(browser.problem == .originalsKept(count: 1))
        #expect(browser.importOutcome == nil)
    }

    @Test func failedImportLeavesOriginalAndNothingInVault() async throws {
        let browser = try await makeBrowser()
        await service.setFailure(.diskFull, for: .importFile)
        let file = try makeFile("a.pdf")
        await browser.importFiles([file], into: nil)
        #expect(browser.importOutcome?.failures.map(\.error) == [.diskFull])
        #expect(browser.importOutcome?.originals.isEmpty == true)
        await browser.moveOriginalsToTrash()
        #expect(exists(file) && browser.items.isEmpty && browser.problem == nil)
    }

    @Test func filesAddedDuringImportJoinIt() async throws {
        let browser = try await makeBrowser()
        let folder = try await service.createFolder(named: "Folder", in: nil).id
        let first = try makeFile("a.pdf")
        let second = try makeFile("b.pdf")
        let running = Task { await browser.importFiles([first], into: nil) }
        while browser.importProgress == nil { await Task.yield() }
        await browser.importFiles([second], into: folder)
        #expect(browser.importProgress?.totalFiles == 2)
        await running.value
        #expect(browser.importOutcome?.originals.count == 2)
        #expect(try await service.children(of: folder).map(\.name) == ["b.pdf"])
    }

    @Test func cancelledImportKeepsFinishedFiles() async throws {
        let browser = try await makeBrowser()
        let files = try (1...50).map { try makeFile("\($0).txt") }
        let running = Task { await browser.importFiles(files, into: nil) }
        while (browser.importProgress?.finishedFiles ?? 0) < 2 { await Task.yield() }
        browser.cancelImport()
        await running.value
        #expect((2..<50).contains(browser.items.count))
        #expect(browser.importOutcome?.originals.count == browser.items.count)
        #expect(browser.importOutcome?.failures.isEmpty == true && browser.importProgress == nil)
    }

    @Test func lockEndsImportWithoutQuestion() async throws {
        let browser = try await makeBrowser()
        let files = try (1...50).map { try makeFile("\($0).txt") }
        let running = Task { await browser.importFiles(files, into: nil) }
        while (browser.importProgress?.finishedFiles ?? 0) < 2 { await Task.yield() }
        await service.lock()
        await running.value
        #expect(browser.isLocked && browser.importOutcome == nil && browser.importProgress == nil)
        #expect(browser.problem == nil && locks == 1)
        #expect(files.allSatisfy(exists))
    }

    @Test func overallProgressCountsFinishedFiles() {
        let progress = ImportProgress(fileName: "a.pdf", finishedFiles: 1, totalFiles: 4, fraction: 0.5)
        #expect(progress.overall == 0.375)
    }
}
