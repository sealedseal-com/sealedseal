import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

/// Which header counts on this device and which one is sent.
struct StoredHeadersTests {
    private let vault: TestVault
    private let store: VaultStore
    private let sync: SyncStore
    private let original: VaultHeader

    init() throws {
        vault = try TestVault()
        store = try vault.create()
        sync = try SyncStore(root: vault.root)
        original = try #require(try VaultStore.storedHeader(at: vault.root))
    }

    /// Another version of the header, with a new recovery key.
    private func changed(_ header: VaultHeader) throws -> VaultHeader {
        try header.replacingRecoveryKey(vaultKey: vault.vaultKey).header
    }

    private func headers() throws -> StoredHeaders { try #require(try VaultStore.storedHeaders(at: vault.root)) }

    @discardableResult private func take(_ header: VaultHeader?) async throws -> HeaderStep {
        try await sync.takeCloudHeader(header.map(VaultStore.encoded), seen: headers())
    }

    private func send(_ header: VaultHeader) throws -> HeaderStep { .send(try VaultStore.encoded(header)) }

    // MARK: Received

    @Test func receivedHeaderCountsOnlyAfterItOpenedVault() async throws {
        let other = try changed(original)
        try await sync.receive(
            ReceivedPage(
                changes: .catalog(entries: [], header: try VaultStore.encoded(other)), token: Data([1])))
        #expect(try await sync.needsHeaderCheck())
        #expect(try headers().received == nil)
        #expect(try await take(other) == .done)
        #expect(try await !sync.needsHeaderCheck())
        #expect(try headers().current == original)
        #expect(try headers().received == .unproven(other))
        #expect(try headers().notice == .changedElsewhere)

        // Not that one.
        try await store.acceptReceivedHeader(changed(original))
        #expect(try headers().current == original)
        try await store.acceptReceivedHeader(other)
        #expect(try headers().current == other)
        #expect(try headers().notice == nil)
    }

    @Test func damagedHeaderIsOnlyNoted() async throws {
        let text = try #require(String(bytes: try VaultStore.encoded(original), encoding: .utf8))
        let part = original.wrappedByPassword.base64EncodedString().replacing("/", with: "\\/")
        let cases: [(Data, StoredHeaders.Received)] = [
            (Data("damaged".utf8), .damaged),
            (Data(), .damaged),
            (Data(text.replacing(part, with: "AAAA").utf8), .damaged),
            (Data(text.replacing("\"version\":1", with: "\"version\":2").utf8), .newerVersion),
        ]
        for (data, received) in cases {
            try await sync.receive(
                ReceivedPage(changes: .catalog(entries: [], header: data), token: Data([1])))
            #expect(try await sync.needsHeaderCheck())
            #expect(try await sync.takeCloudHeader(data, seen: headers()) == .done)
            #expect(try headers().current == original)
            #expect(try headers().received == received)
            #expect(try headers().notice == (received == .damaged ? .damagedInCloud : .newerVersion))
        }
        // Repaired by another device.
        try await take(original)
        #expect(try headers().notice == nil)
    }

    @Test func headerOfAnotherVaultIsNotTaken() async throws {
        let foreign = try VaultHeader.create(password: "other", kdf: original.kdf).header
        try await store.setPendingHeader(changed(original), replacing: original)
        let before = try headers()
        await #expect(throws: StorageError.wrongVaultKey) { try await take(foreign) }
        #expect(try headers() == before)
    }

    // MARK: Changes made here

    @Test func pendingHeaderCountsWhenCloudHasIt() async throws {
        let new = try changed(original)
        try await store.setPendingHeader(new, replacing: original, hasNewRecoveryKey: true)
        #expect(try headers().current == original)
        #expect(try headers().notice == .unconfirmed)
        // Not saved yet, nothing there, or damaged there.
        #expect(try await take(original) == send(new))
        #expect(try await take(nil) == send(new))
        #expect(try await sync.takeCloudHeader(Data([1]), seen: headers()) == send(new))
        #expect(try await take(new) == .done)
        #expect(try headers().current == new)
        #expect(try headers().pending == nil)
        #expect(try headers().notice == nil)
        #expect(try headers().isRecoveryKeyUnseen)
        try VaultStore.confirmRecoveryKey(at: vault.root)
        #expect(try !headers().isRecoveryKeyUnseen)
    }

    /// The first change may or may not have reached iCloud before the second one was made.
    @Test(arguments: [false, true]) func secondChangeReplacesFirst(isFirstThere: Bool) async throws {
        let first = try changed(original)
        let second = try changed(first)
        try await store.setPendingHeader(first, replacing: original, isValidHere: true)
        #expect(try headers().current == first)
        try await store.setPendingHeader(second, replacing: first, isValidHere: true)
        #expect(try await take(isFirstThere ? first : original) == send(second))
        #expect(try await take(second) == .done)
        #expect(try headers().current == second)
    }

    @Test func changeMadeElsewhereWins() async throws {
        let new = try changed(original)
        let other = try changed(original)
        try await store.setPendingHeader(new, replacing: original, hasNewRecoveryKey: true)
        try VaultStore.confirmRecoveryKey(at: vault.root)
        #expect(try await take(other) == .done)
        #expect(try headers().pending == nil)
        #expect(try headers().current == original)
        #expect(try headers().received == .unproven(other))
        #expect(try headers().notice == .refused)
        // The key the user has saved does not open anything, also when that is confirmed only now.
        #expect(try headers().isRecoveryKeyUnseen)
        try await store.acceptReceivedHeader(other)
        try VaultStore.confirmRecoveryKey(at: vault.root)
        #expect(try headers().isRecoveryKeyUnseen)

        try await store.setPendingHeader(changed(other), replacing: other, hasNewRecoveryKey: true)
        try VaultStore.confirmRecoveryKey(at: vault.root)
        #expect(try !headers().isRecoveryKeyUnseen)
    }

    @Test func canceledChangeRemovesOnlyItsOwnMark() async throws {
        let new = try changed(original)
        try await store.setPendingHeader(new, replacing: original, hasNewRecoveryKey: true)
        #expect(try await sync.cancelPendingHeader(new, refusedSends: 0))
        #expect(try await !sync.cancelPendingHeader(new, refusedSends: 0))
        #expect(try headers().pending == nil)
        #expect(try !headers().isRecoveryKeyUnseen)

        try await store.setPendingHeader(new, replacing: original, hasNewRecoveryKey: true)
        try await take(new)
        let next = try changed(new)
        try await store.setPendingHeader(next, replacing: new, hasNewRecoveryKey: true)
        #expect(try await sync.cancelPendingHeader(next, refusedSends: 0))
        #expect(try headers().current == new)
        #expect(try headers().isRecoveryKeyUnseen)
    }

    /// A cycle may have sent it too, and its answer was lost. A new recovery key would then be valid without the user
    /// having it.
    @Test func changeThatMayBeInCloudIsNotTakenBack() async throws {
        let new = try changed(original)
        try await store.setPendingHeader(new, replacing: original, hasNewRecoveryKey: true)
        #expect(try await take(original) == send(new))
        #expect(try await take(original) == send(new))
        #expect(try await !sync.cancelPendingHeader(new, refusedSends: 1))
        #expect(try headers().pending == new)
        #expect(try headers().isRecoveryKeyUnseen)
        #expect(try await sync.cancelPendingHeader(new, refusedSends: 2))
        #expect(try headers().pending == nil)
    }

    /// The change was made while the request was running, so its answer says nothing about it.
    @Test func answerFromBeforeChangeIsNotUsed() async throws {
        let seen = try headers()
        let new = try changed(original)
        try await store.setPendingHeader(new, replacing: original)
        #expect(try await sync.takeCloudHeader(try VaultStore.encoded(changed(original)), seen: seen) == .askAgain)
        #expect(try headers().pending == new)
    }

    /// Made by a version of the app that did not see the damage; it must not be sent forever.
    @Test func ownDamagedHeaderIsRecognized() async throws {
        let text = try #require(String(bytes: try VaultStore.encoded(original), encoding: .utf8))
        let part = original.wrappedByRecovery.base64EncodedString().replacing("/", with: "\\/")
        let damaged = try JSONDecoder().decode(
            VaultHeader.self, from: Data(text.replacing(part, with: "AAAA").utf8))
        #expect(damaged.isRecoveryPartDamaged)
        try await store.setPendingHeader(damaged, replacing: original)
        #expect(try await take(damaged) == .done)
        #expect(try headers().current == damaged)
        #expect(try await take(damaged) == .done)
        #expect(try headers().notice == nil)
    }
}
