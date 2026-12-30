import Foundation
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Files from the share extension, which wait outside of the vault.
@MainActor @Suite(.timeLimit(.minutes(5))) struct SharedFilesTests {
    private struct WrongPhase: Error {}

    private let password = "correct horse battery"
    private let service: InMemoryVaultService
    private let model: AppModel

    init() {
        service = InMemoryVaultService(password: password)
        model = AppModel(service: service)
    }

    private func unlock() async throws -> VaultBrowser {
        await model.start()
        guard case .locked(let unlock) = model.phase else { throw WrongPhase() }
        unlock.password = password
        await unlock.submit()
        return try browser()
    }

    private func browser() throws -> VaultBrowser {
        guard case .unlocked(let browser) = model.phase else { throw WrongPhase() }
        return browser
    }

    private func wait(_ isDone: () async -> Bool) async { while await !isDone() { await Task.yield() } }

    @Test func returnToOpenVaultTakesOver() async throws {
        _ = try await unlock()
        await wait { await service.takeOverCount == 1 }
        model.isCovered = true
        #expect(await service.takeOverCount == 1)
        model.isCovered = false
        await wait { await service.takeOverCount == 2 }

        await model.lock()
        await model.takeOverSharedFiles()
        #expect(await service.takeOverCount == 2)
    }

    @Test func failedTakeOverIsReported() async throws {
        await service.setSharedFileProblems([.damaged, .newerVersion])
        let browser = try await unlock()
        await wait { browser.problem != nil }
        #expect(browser.problem == .sharedFilesWait([.damaged, .newerVersion]))
    }

    /// The files stay where they are, so every take-over finds them again.
    @Test func sameProblemIsReportedOnce() async throws {
        _ = try await unlock()
        await wait { await service.takeOverCount == 1 }
        await service.setSharedFileProblems([.damaged, .newerVersion])
        await model.takeOverSharedFiles()
        #expect(try browser().problem != nil)
        try browser().problem = nil
        await service.setSharedFileProblems([.newerVersion, .damaged])
        await model.takeOverSharedFiles()
        #expect(try browser().problem == nil)

        await service.setSharedFileProblems([.newerVersion, .damaged, .damaged])
        await model.takeOverSharedFiles()
        #expect(try browser().problem == .sharedFilesWait([.newerVersion, .damaged, .damaged]))

        // Solved, so the next one is new.
        try browser().problem = nil
        await service.setSharedFileProblems([])
        await model.takeOverSharedFiles()
        await service.setSharedFileProblems([.damaged])
        await model.takeOverSharedFiles()
        #expect(try browser().problem == .sharedFilesWait([.damaged]))
    }

    @Test func otherProblemIsNotReplaced() async throws {
        _ = try await unlock()
        await wait { await service.takeOverCount == 1 }
        try browser().problem = .openFileDeleted
        await service.setSharedFileProblems([.failed(.diskFull)])
        await model.takeOverSharedFiles()
        #expect(try browser().problem == .openFileDeleted)
        try browser().problem = nil
        await model.takeOverSharedFiles()
        #expect(try browser().problem == .sharedFilesWait([.failed(.diskFull)]))
    }

    /// What the user can do something about comes first.
    @Test(
        arguments: [
            ([.damaged, .newerVersion, .failed(.diskFull)], VaultError.diskFull.message.key),
            ([.damaged, .newerVersion], "A newer version of SealedSeal is needed. Update the app."),
            ([.damaged], "The saved data is damaged. Share the originals again."),
        ] as [([SharedFileProblem], String)])
    func messageSaysWhatToDo(problems: [SharedFileProblem], expected: String) {
        #expect(BrowserProblem.sharedFilesWait(problems).message?.key == expected)
    }
}
