import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// The one line about the sync of the whole vault.
@MainActor @Suite(.timeLimit(.minutes(1))) struct VaultSyncStatusTests {
    private struct WrongPhase: Error {}

    private let password = "correct horse battery"
    private let start = Date()

    private func unlockedModel(_ service: InMemoryVaultService) async throws -> AppModel {
        let model = AppModel(service: service)
        await model.start()
        guard case .locked(let unlock) = model.phase else { throw WrongPhase() }
        unlock.password = password
        await unlock.submit()
        return model
    }

    /// Waits for the change itself, not for a time.
    private func wait(_ isExpected: @escaping @MainActor @Sendable () -> Bool) async {
        for await isDone in Observations({ isExpected() }) where isDone { return }
    }

    private func state(_ change: (inout SyncState) -> Void) -> SyncState {
        var state = SyncState()
        (state.phase, state.checkedAt) = (.idle, start)
        change(&state)
        return state
    }

    @Test func statusSaysFirstWhatStopsTheSync() {
        #expect(VaultSyncStatus(SyncState(), isCurrent: true) == nil)
        #expect(VaultSyncStatus(state { _ in }, isCurrent: true) == .synchronized)
        #expect(VaultSyncStatus(state { $0.phase = .fetching }, isCurrent: true) == .synchronizing)
        #expect(VaultSyncStatus(state { $0.waitingBytes = 5 }, isCurrent: true) == .uploading(bytes: 5))
        // The structure matters more than the content.
        let both = state { ($0.waitingBytes, $0.waitingChanges) = (5, 2) }
        #expect(VaultSyncStatus(both, isCurrent: true) == .waitingChanges(2))
        #expect(VaultSyncStatus(state { $0.waitingChanges = 2 }, isCurrent: true) == .waitingChanges(2))
        // Only what can be sent now counts as being uploaded.
        #expect(
            VaultSyncStatus(state { ($0.waitingBytes, $0.wifiBytes) = (5, 3) }, isCurrent: true) == .uploading(bytes: 2)
        )
        #expect(
            VaultSyncStatus(state { ($0.waitingBytes, $0.wifiBytes) = (5, 5) }, isCurrent: true)
                == .waitingForWiFi(bytes: 5))
        #expect(VaultSyncStatus(state { $0.loadedItems = 3 }, isCurrent: true) == .loadingCatalog(items: 3))
        #expect(VaultSyncStatus(state { $0.failure = .cloud(code: 1) }, isCurrent: true) == .failed(.cloud(code: 1)))
        let pauses: [(SyncState.Pause, VaultSyncStatus)] = [
            (.offline, .offline), (.stalled, .stalled), (.busy, .busy()), (.storageFull, .storageFull),
            (.deviceFull, .deviceFull),
            (.noAccount, .signedOut),
            (.otherAccount, .otherAccount), (.otherVault, .otherVault), (.removedFromCloud, .removedFromCloud),
        ]
        for (pause, status) in pauses {
            let paused = state { ($0.pause, $0.waitingBytes, $0.failure) = (pause, 5, .cloud(code: 1)) }
            #expect(VaultSyncStatus(paused, isCurrent: true) == status)
        }
    }

    /// A percentage that does not move is not enough.
    @Test func statusSaysWhyTransfersStand() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let busy = try #require(VaultSyncStatus(state { ($0.pause, $0.retryAt) = (.busy, date) }, isCurrent: true))
        #expect(busy == .busy(until: date))
        let time = date.formatted(.dateTime.hour().minute())
        #expect(String(localized: busy.title).contains(time))
        #expect(try String(localized: #require(busy.explanation)).contains(time))
        #expect(VaultSyncStatus.stalled.explanation != nil)

        let resumed = VaultSyncStatus(state { ($0.waitingBytes, $0.wasInterrupted) = (5, true) }, isCurrent: true)
        #expect(resumed == .uploading(bytes: 5, wasInterrupted: true))
        #expect(resumed?.explanation != nil)
        #expect(VaultSyncStatus.uploading(bytes: 5).explanation == nil)
    }

    /// "Synchronized" is a promise about the other devices too.
    @Test func statusDoesNotPromiseMoreThanIsKnown() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let old = state { $0.checkedAt = date }
        #expect(VaultSyncStatus(old, isCurrent: false) == .lastChecked(date))
        #expect(VaultSyncStatus(state { $0.checkedAt = nil }, isCurrent: false) == .catchingUp)
        // A device that was away first finds out what has changed, whatever it has to upload.
        let back = state { ($0.checkedAt, $0.phase, $0.waitingBytes, $0.waitingChanges) = (date, .fetching, 5, 1) }
        #expect(VaultSyncStatus(back, isCurrent: false) == .catchingUp)
        #expect(VaultSyncStatus(back, isCurrent: true) == .waitingChanges(1))
        #expect(VaultSyncStatus(state { $0.unreadableItems = 2 }, isCurrent: true) == .unreadable(2))
        #expect(VaultSyncStatus(state { $0.itemsWithoutFolder = 2 }, isCurrent: true) == .withoutFolder(2))
        #expect(VaultSyncStatus(state { $0.hasFilesToFinish = true }, isCurrent: true) == .synchronizing)

        let time = date.formatted(.dateTime.day().month().hour().minute())
        #expect(String(localized: VaultSyncStatus.lastChecked(date).title) == "Last checked \(time)")
        let statuses: [VaultSyncStatus] = [.catchingUp, .lastChecked(date), .unreadable(2), .withoutFolder(5)]
        let titles = try zip(statuses, [nil, nil, 2, 5]).map { status, count in
            try StringCatalogTests.text(
                status.title, in: "cs", argument: count.map(String.init) ?? "1. 1. 9:00", count: count)
        }
        #expect(
            titles == [
                "Kontrolují se změny…", "Poslední kontrola 1. 1. 9:00", "2 položky nelze přečíst",
                "5 položek čeká na svou složku",
            ])
        for status in statuses { #expect(status.explanation != nil && !status.canTryAgain) }
    }

    /// Time passes without any new state, for example in a suspended app.
    @Test func checkExpires() async throws {
        let service = InMemoryVaultService(password: password)
        let sync = try await unlockedModel(service).sync
        let date = Date(timeIntervalSinceNow: 0.3 - SyncModel.checkValidity)
        service.setSyncState(state { $0.checkedAt = date })
        await wait { sync.status == .lastChecked(date) }
        // A new check is no reason to read the items again.
        var reads = 0
        sync.onProgress = { reads += 1 }
        service.setSyncState(state { _ in })
        await wait { sync.status == .synchronized }
        #expect(reads == 0)
    }
}
