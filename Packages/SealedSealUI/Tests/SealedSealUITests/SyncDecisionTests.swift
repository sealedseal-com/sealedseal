import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// The questions about a vault that was removed from iCloud or belongs to another account.
@MainActor @Suite(.timeLimit(.minutes(1))) struct SyncDecisionTests {
    private struct WrongPhase: Error {}

    private let service = InMemoryVaultService(password: "made up password")

    /// An unlocked vault with these files whose sync is stopped by `pause`.
    private func paused(_ pause: SyncState.Pause, files: [(String, ItemState)] = []) async throws -> AppModel {
        let model = AppModel(service: service)
        await model.start()
        guard case .locked(let unlock) = model.phase else { throw WrongPhase() }
        unlock.password = "made up password"
        await unlock.submit()
        await service.setSynchronized(true)
        for (name, state) in files {
            await service.setState(state, of: try await service.addFile(named: name, content: Data("a".utf8)).id)
        }
        var state = SyncState()
        (state.phase, state.pause, state.checkedAt) = (.idle, pause, Date())
        service.setSyncState(state)
        await wait { model.sync.state.pause == pause }
        await model.sync.refresh()
        return model
    }

    /// Waits for the change itself, not for a time.
    private func wait(_ isExpected: @escaping @MainActor @Sendable () -> Bool) async {
        for await isDone in Observations({ isExpected() }) where isDone { return }
    }

    @Test func onlyTwoStatesNeedDecision() {
        let others: [VaultSyncStatus] = [
            .synchronized, .synchronizing, .uploading(bytes: 1), .waitingChanges(1), .loadingCatalog(items: 1),
            .offline,
            .busy(), .stalled, .storageFull, .deviceFull, .signedOut, .otherVault, .failed(.cloud(code: 1)),
        ]
        #expect(others.allSatisfy { !$0.needsDecision })
        #expect(VaultSyncStatus.removedFromCloud.needsDecision && VaultSyncStatus.otherAccount.needsDecision)
    }

    @Test func removedVaultIsUploadedAgain() async throws {
        let sync = try await paused(
            .removedFromCloud, files: [("b.txt", .missing), ("a.txt", .missing), ("c.txt", .onDevice)]
        ).sync
        #expect(sync.missingFiles.map(\.name) == ["a.txt", "b.txt"])
        sync.decision = .uploadAgain
        #expect(sync.status == .removedFromCloud)
        await sync.confirm(.uploadAgain)
        #expect(sync.decision == nil && sync.error == nil)
        await wait { sync.status == .synchronized }
        // Until another device uploads them or the user deletes them.
        await sync.refresh()
        #expect(sync.missingFiles.count == 2)
    }

    @Test func removedVaultStaysOnlyHere() async throws {
        await service.setCloudVault(.none)
        let model = try await paused(.removedFromCloud, files: [("a.txt", .missing)])
        let before = model.syncSettingsID
        await model.sync.confirm(.keepOnDevice)
        await wait { model.sync.status == nil }
        // So the settings read everything again.
        #expect(model.syncSettingsID != before)
        await model.sync.refresh()
        #expect(model.sync.missingFiles.map(\.name) == ["a.txt"])
        #expect(model.sync.cloud == CloudVaultState.none)
    }

    @Test func otherAccountIsUsedAfterWarning() async throws {
        let files: [(String, ItemState)] = [
            ("a.txt", .onDevice), ("b.txt", .inCloudOnly), ("c.txt", .partial(percent: 50)), ("d.txt", .missing),
            ("e.txt", .notUploadedYet),
        ]
        let sync = try await paused(.otherAccount, files: files).sync
        await sync.askAboutAccount()
        #expect(sync.decision == .useAccount(incompleteFiles: 3))
        await sync.confirm(.useAccount(incompleteFiles: 3))
        await wait { sync.status == .synchronized }
        #expect(sync.decision == nil && sync.error == nil)
    }

    @Test func accountWithVaultIsRefused() async throws {
        await service.setCloudVault(.found)
        let sync = try await paused(.otherAccount).sync
        await sync.askAboutAccount()
        await sync.confirm(.useAccount(incompleteFiles: 0))
        #expect(sync.error == .cloudVaultExists)
        #expect(sync.status == .otherAccount)
    }

    /// The user may sign in to the original account while the question is shown.
    @Test func questionDisappearsWithItsReason() async throws {
        let sync = try await paused(.otherAccount).sync
        await sync.askAboutAccount()
        #expect(sync.decision != nil)
        var state = SyncState()
        (state.phase, state.checkedAt) = (.idle, Date())
        service.setSyncState(state)
        await wait { sync.status == .synchronized }
        #expect(sync.decision == nil)
        await sync.askAboutAccount()
        #expect(sync.decision == nil)
    }

    @Test func lockForgetsNamesAndQuestion() async throws {
        let model = try await paused(.removedFromCloud, files: [("a.txt", .missing)])
        model.sync.decision = .uploadAgain
        await model.lock()
        #expect(model.sync.missingFiles.isEmpty && model.sync.decision == nil)
        await model.sync.refresh()
        #expect(model.sync.missingFiles.isEmpty)
    }

    @Test func warningIsOnlyAboutIncompleteFiles() throws {
        #expect(SyncDecision.useAccount(incompleteFiles: 0).warning.isEmpty)
        #expect(SyncDecision.uploadAgain.warning.isEmpty && SyncDecision.keepOnDevice.warning.isEmpty)
        let starts = [
            1: ("1 file is not", "1 soubor není"), 3: ("3 files are not", "3 soubory nejsou"),
            5: ("5 files are not", "5 souborů není"),
        ]
        for (count, start) in starts {
            let warning = try #require(SyncDecision.useAccount(incompleteFiles: count).warning.first)
            for (language, text) in [("en", start.0), ("cs", start.1)] {
                let whole = try StringCatalogTests.text(warning, in: language, argument: "\(count)", count: count)
                #expect(whole.hasPrefix(text), "\(whole)")
            }
        }
    }
}
