import CryptoKit
import Foundation
import SQLite3
import SealedSealCore
import SealedSealStorage
import SealedSealUI
import Testing

@testable import SealedSealVault

/// Changing the password and the recovery key on the real storage.
@Suite(.timeLimit(.minutes(5)), .watchdog) struct KeyChangeTests {
    private let password = "correct horse battery"
    private let newPassword = "another long password"
    private let place = TemporaryPlace()

    private func service() -> StoredVaultService { StoredVaultService(root: place.root, hasher: FastHasher()) }

    /// Runs SQL on the database of the vault from outside, to damage it or to make its writes fail.
    private func execute(_ sql: String) throws {
        var handle: OpaquePointer?
        defer { sqlite3_close_v2(handle) }
        try #require(sqlite3_open(place.root.appending(path: "catalog.sqlite").path, &handle) == SQLITE_OK)
        try #require(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
    }

    private func makeHeaderReadOnly() throws {
        for event in ["INSERT", "UPDATE", "DELETE"] {
            try execute(
                "CREATE TRIGGER refuse\(event) BEFORE \(event) ON meta BEGIN SELECT RAISE(ABORT, 'refused'); END")
        }
    }

    private func damageRecoveryPart() throws {
        let header = try #require(try VaultStore.storedHeader(at: place.root))
        let part = header.wrappedByRecovery.base64EncodedString().replacing("/", with: "\\/")
        try execute(
            """
            UPDATE meta SET value = CAST(replace(CAST(value AS TEXT), '\(part)', 'AAAA') AS BLOB) WHERE key = 'header'
            """)
        #expect(try VaultStore.storedHeader(at: place.root)?.isRecoveryPartDamaged == true)
    }

    /// With the real key derivation; each part reopens the vault in a new instance.
    @Test func newPasswordAndRecoveryKeyWorkAfterReopening() async throws {
        let content = Data((0..<(5 << 20)).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let source = place.directory.appending(path: "a.mov")
        try FileManager.default.createDirectory(at: place.directory, withIntermediateDirectories: true)
        try content.write(to: source)
        let oldKey: RecoveryKeyCode
        let newKey: RecoveryKeyCode
        let file: CatalogEntry
        do {
            let service = StoredVaultService(root: place.root)
            oldKey = try await service.createVault(password: password)
            file = try await service.importFile(at: source, into: nil) { _ in }
            try await service.changePassword(from: password, to: newPassword)
            // The vault stays open.
            #expect(try await service.item(file.id).name == "a.mov")
        }
        do {
            let service = StoredVaultService(root: place.root)
            await #expect(throws: VaultError.wrongPassword) { try await service.unlock(password: password) }
            try await service.unlock(password: newPassword)
            newKey = try await service.replaceRecoveryKey(password: newPassword)
            #expect(newKey != oldKey)
        }
        let service = StoredVaultService(root: place.root)
        await #expect(throws: VaultError.wrongRecoveryKey) {
            try await service.unlock(recoveryKey: oldKey, newPassword: password)
        }
        try await service.unlock(password: newPassword)
        await service.lock()
        try await service.unlock(recoveryKey: newKey, newPassword: password)
        // The data was not encrypted again and is still readable.
        let reader = try await service.openContent(file.id)
        #expect(try await reader.read(0..<reader.length) == content)

        let secrets = [password, newPassword, newKey.text].map { Data($0.utf8) } + [newKey.rawBytes]
        for (name, data) in try place.contents() {
            for secret in secrets { #expect(data.range(of: secret) == nil, "\(name)") }
        }
    }

    @Test func wrongPasswordChangesNothing() async throws {
        let service = service()
        let key = try await service.createVault(password: password)
        let header = try VaultStore.storedHeader(at: place.root)
        await #expect(throws: VaultError.wrongPassword) {
            try await service.changePassword(from: "wrong", to: newPassword)
        }
        await #expect(throws: VaultError.wrongPassword) { try await service.replaceRecoveryKey(password: "wrong") }
        #expect(try VaultStore.storedHeader(at: place.root) == header)

        await service.lock()
        await #expect(throws: VaultError.locked) {
            try await service.changePassword(from: password, to: newPassword)
        }
        await #expect(throws: VaultError.locked) { try await service.replaceRecoveryKey(password: password) }
        await #expect(throws: VaultError.locked) { try await service.needsNewRecoveryKey() }
        #expect(try VaultStore.storedHeader(at: place.root) == header)
        try await service.unlock(recoveryKey: key, newPassword: newPassword)
    }

    @Test func failedWriteKeepsOldState() async throws {
        let key: RecoveryKeyCode
        do {
            let service = service()
            key = try await service.createVault(password: password)
            try makeHeaderReadOnly()
            await #expect(throws: VaultError.self) {
                try await service.changePassword(from: password, to: newPassword)
            }
            await #expect(throws: VaultError.self) { try await service.replaceRecoveryKey(password: password) }
            // The open vault keeps working.
            _ = try await service.createFolder(named: "A", in: nil)
        }
        let service = service()
        await #expect(throws: VaultError.wrongPassword) { try await service.unlock(password: newPassword) }
        try await service.unlock(password: password)
        await service.lock()
        for event in ["INSERT", "UPDATE", "DELETE"] { try execute("DROP TRIGGER refuse\(event)") }
        try await service.unlock(recoveryKey: key, newPassword: newPassword)
    }

    @Test func damagedRecoveryPartIsReportedAndRepaired() async throws {
        let oldKey: RecoveryKeyCode
        do {
            let service = service()
            oldKey = try await service.createVault(password: password)
            #expect(try await !service.needsNewRecoveryKey())
        }
        try damageRecoveryPart()
        let service = service()
        await #expect(throws: VaultError.vaultDamaged) {
            try await service.unlock(recoveryKey: oldKey, newPassword: newPassword)
        }
        try await service.unlock(password: password)
        #expect(try await service.needsNewRecoveryKey())
        let newKey = try await service.replaceRecoveryKey(password: password)
        #expect(try await !service.needsNewRecoveryKey())
        await service.lock()
        try await service.unlock(recoveryKey: newKey, newPassword: newPassword)
    }

    /// Both read the header and write it back; neither may undo the other.
    @Test func changesAtTheSameTimeAreBothKept() async throws {
        let service = service()
        _ = try await service.createVault(password: password)
        var current = password
        for round in 0..<20 {
            // The recovery key is requested first, so that it always gets the password that is still valid.
            async let replacing = service.replaceRecoveryKey(password: password)
            async let changing: Void = service.changePassword(from: password, to: "password of round \(round)")
            let key = try? await replacing
            try await changing
            current = "password of round \(round)"
            await service.lock()
            try await service.unlock(password: current)
            await service.lock()
            if let key {
                try await service.unlock(recoveryKey: key, newPassword: password)
            } else {
                // The change of the password came first.
                try await service.unlock(password: current)
                try await service.changePassword(from: current, to: password)
            }
        }
    }

    /// Success means changed and a failure means unchanged, wherever the lock comes.
    @Test func lockDuringChangeLeavesOneValidPassword() async throws {
        let (derivations, continuation) = AsyncStream.makeStream(of: Void.self)
        do { _ = try await self.service().createVault(password: password) }
        let service = StoredVaultService(
            root: place.root,
            hasher: FastHasher {
                continuation.yield()
                Thread.sleep(forTimeInterval: 0.02)
            })
        var iterator = derivations.makeAsyncIterator()
        try await service.unlock(password: password)
        await iterator.next()

        let changing = Task { try await service.changePassword(from: password, to: newPassword) }
        await iterator.next()
        await service.lock()
        let isChanged = await (try? changing.value) != nil
        await #expect(throws: VaultError.locked) { try await service.children(of: nil) }
        await #expect(throws: VaultError.wrongPassword) {
            try await service.unlock(password: isChanged ? password : newPassword)
        }
        try await service.unlock(password: isChanged ? newPassword : password)
    }
}
