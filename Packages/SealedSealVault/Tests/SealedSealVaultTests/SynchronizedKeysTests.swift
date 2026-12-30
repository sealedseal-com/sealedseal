import Foundation
import SQLite3
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import SealedSealUI
import Synchronization
import Testing

@testable import SealedSealSync
@testable import SealedSealVault

/// Changes of the password and of the recovery key of a vault that is on two devices.
@Suite(.timeLimit(.minutes(5)), .watchdog) struct SynchronizedKeysTests {
    private let password = "correct horse battery"
    private let newPassword = "another long password"
    private let cloud = FakeCloud()

    private struct Devices {
        var mac: TestDevice
        let phone: TestDevice
        let key: RecoveryKeyCode
    }

    private func devices() async throws -> Devices {
        let uploaded = try await UploadedVault.make(in: cloud, password: password)
        let phone = await TestDevice(cloud)
        try await phone.service.joinVault(password: password)
        await phone.sync()
        return Devices(mac: uploaded.mac, phone: phone, key: uploaded.key)
    }

    /// Of the header in iCloud.
    private func sealedHeader() async throws -> Data {
        try #require(await cloud.records(in: .catalog)[SyncStore.headerName]).sealed
    }

    private func headerInCloud() async throws -> VaultHeader {
        try JSONDecoder().decode(VaultHeader.self, from: await sealedHeader())
    }

    private func headers(_ device: TestDevice) throws -> StoredHeaders {
        try #require(try VaultStore.storedHeaders(at: device.place.root))
    }

    private func opens(_ header: VaultHeader, _ key: RecoveryKeyCode) -> Bool {
        (try? header.unlock(recoveryKey: RecoveryKey(rawBytes: key.rawBytes))) != nil
    }

    private func reopen(_ device: TestDevice, _ password: String) async throws {
        await device.service.lock()
        try await device.service.unlock(password: password)
    }

    private func execute(_ sql: String, on device: TestDevice) throws {
        var handle: OpaquePointer?
        defer { sqlite3_close_v2(handle) }
        try #require(sqlite3_open(device.place.root.appending(path: "catalog.sqlite").path, &handle) == SQLITE_OK)
        try #require(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
    }

    private func refuseWrites(of key: String, on device: TestDevice) throws {
        try execute(
            """
            CREATE TRIGGER refuse BEFORE INSERT ON meta WHEN NEW.key = '\(key)'
            BEGIN SELECT RAISE(ABORT, 'refused'); END
            """, on: device)
    }

    /// The requests of a change: the account, the zones and the header, then the same again and the save.
    private func failSave(_ failure: FakeCloud.Failure) async {
        await cloud.fail(failure, at: await cloud.calls.count + 7)
    }

    // MARK: The three steps

    @Test func passwordChangeNeedsConnection() async throws {
        let devices = try await devices()
        let (mac, phone) = (devices.mac, devices.phone)
        let before = try await sealedHeader()
        mac.cloud.setOffline(true)
        await #expect(throws: VaultError.cloudUnavailable) {
            try await mac.service.changePassword(from: password, to: newPassword)
        }
        await #expect(throws: VaultError.cloudUnavailable) {
            try await mac.service.replaceRecoveryKey(password: password)
        }
        mac.cloud.setOffline(false)
        #expect(try headers(mac).pending == nil)
        #expect(try await sealedHeader() == before)
        await #expect(throws: VaultError.wrongPassword) { try await reopen(mac, newPassword) }
        try await reopen(mac, password)
        try await reopen(phone, password)
        await mac.sync()

        await #expect(throws: VaultError.wrongPassword) {
            try await mac.service.changePassword(from: "wrong", to: newPassword)
        }
        try await mac.service.changePassword(from: password, to: newPassword)
        // The other device gets it also while it is locked.
        await phone.service.lock()
        await phone.sync()
        for device in [mac, phone] {
            try await reopen(device, newPassword)
            await #expect(throws: VaultError.wrongPassword) { try await reopen(device, password) }
            #expect(try headers(device).notice == nil)
        }
    }

    @Test func newRecoveryKeySurvivesLocalFailure() async throws {
        let mac = try await devices().mac
        try refuseWrites(of: "header", on: mac)
        let key = try await mac.service.replaceRecoveryKey(password: password)
        #expect(try await opens(headerInCloud(), key))
        #expect(try !opens(headers(mac).current, key))
        #expect(try headers(mac).notice == .unconfirmed)
        try execute("DROP TRIGGER refuse", on: mac)
        await mac.sync()
        #expect(try opens(headers(mac).current, key))
        #expect(try headers(mac).notice == nil)
    }

    @Test func pendingHeaderIsStoredBeforeSending() async throws {
        let devices = try await devices()
        let mac = devices.mac
        try refuseWrites(of: "pending_header", on: mac)
        let saves = await cloud.calls.count { $0.operation == .save }
        await #expect(throws: VaultError.self) { try await mac.service.replaceRecoveryKey(password: password) }
        #expect(await cloud.calls.count { $0.operation == .save } == saves)
        #expect(try await opens(headerInCloud(), devices.key))
        #expect(try opens(headers(mac).current, devices.key))
        #expect(try await !mac.service.needsNewRecoveryKey())
    }

    @Test(arguments: [false, true]) func lostResponseOfNewRecoveryKeyIsResolved(isStored: Bool) async throws {
        let devices = try await devices()
        let mac = devices.mac
        await failSave(isStored ? .afterStoring(.offline) : .before(.offline))
        let key = try await mac.service.replaceRecoveryKey(password: password)
        #expect(try await opens(headerInCloud(), key) == isStored)
        // Either key may be valid now.
        #expect(try headers(mac).notice == .unconfirmed)
        await mac.waitForState { $0.keyNotice == .unconfirmed }
        await mac.sync()
        #expect(try await opens(headerInCloud(), key))
        #expect(try opens(headers(mac).current, key))
        await mac.waitForState { $0.keyNotice == nil }
        // The other device needs its password once more to take it over.
        await devices.phone.sync()
        try await reopen(devices.phone, password)
        #expect(try opens(headers(devices.phone).current, key))
    }

    @Test func refusalKeepsOldKeys() async throws {
        let devices = try await devices()
        let mac = devices.mac
        // The connection is lost after the new header was stored, but before it was sent.
        for request in 4...6 {
            await cloud.fail(.before(.offline), at: await cloud.calls.count + request)
            await #expect(throws: VaultError.cloudUnavailable) {
                try await mac.service.replaceRecoveryKey(password: password)
            }
            #expect(try headers(mac).pending == nil)
            #expect(try headers(mac).notice == nil)
        }
        await failSave(.before(.storageFull))
        await #expect(throws: VaultError.cloud(code: 25)) {
            try await mac.service.replaceRecoveryKey(password: password)
        }
        #expect(try headers(mac).pending == nil)
        #expect(try await !mac.service.needsNewRecoveryKey())
        mac.cloud.signIn(to: "other")
        await #expect(throws: VaultError.noCloudAccount) {
            try await mac.service.changePassword(from: password, to: newPassword)
        }
        #expect(await cloud.records(in: .catalog, account: "other").isEmpty)
        #expect(try await opens(headerInCloud(), devices.key))
        try await reopen(mac, password)
    }

    @Test func unseenRecoveryKeyIsOfferedAgain() async throws {
        let mac = try await devices().mac
        _ = try await mac.service.replaceRecoveryKey(password: password)
        #expect(try await mac.service.needsNewRecoveryKey())
        // The mark is in the database, so it does not matter how the app ended.
        try await reopen(mac, password)
        #expect(try await mac.service.needsNewRecoveryKey())
        let key = try await mac.service.replaceRecoveryKey(password: password)
        await mac.service.lock()
        try await mac.service.confirmRecoveryKey()
        try await mac.service.unlock(recoveryKey: key, newPassword: newPassword)
        #expect(try await !mac.service.needsNewRecoveryKey())
    }

    // MARK: A forgotten password

    @Test func forgottenPasswordWorksOffline() async throws {
        let devices = try await devices()
        let (mac, phone) = (devices.mac, devices.phone)
        mac.cloud.setOffline(true)
        await mac.service.lock()
        try await mac.service.unlock(recoveryKey: devices.key, newPassword: newPassword)
        try await reopen(mac, newPassword)
        await #expect(throws: VaultError.wrongPassword) { try await reopen(mac, password) }
        #expect(try headers(mac).notice == .unconfirmed)
        mac.cloud.setOffline(false)
        await mac.sync()
        #expect(try headers(mac).notice == nil)
        await phone.sync()
        try await reopen(phone, newPassword)
        await #expect(throws: VaultError.wrongPassword) { try await reopen(phone, password) }
    }

    @Test func passwordFromOtherDeviceWins() async throws {
        let devices = try await devices()
        let (mac, phone) = (devices.mac, devices.phone)
        mac.cloud.setOffline(true)
        await mac.service.lock()
        try await mac.service.unlock(recoveryKey: devices.key, newPassword: newPassword)
        try await phone.service.changePassword(from: password, to: "password of the phone")
        let there = try await sealedHeader()
        mac.cloud.setOffline(false)
        await mac.sync()
        #expect(try await sealedHeader() == there)
        await mac.waitForState { $0.keyNotice == .refused }
        // Nobody stays locked out before the valid password is used here.
        try await reopen(mac, newPassword)
        try await reopen(mac, "password of the phone")
        await #expect(throws: VaultError.wrongPassword) { try await reopen(mac, newPassword) }
        #expect(try headers(mac).notice == nil)
    }

    /// Not only after the first cycle, which may take long.
    @Test(arguments: [false, true]) func noticeIsShownAtOnceAfterRestart(isRefused: Bool) async throws {
        var devices = try await devices()
        if isRefused {
            devices.mac.cloud.setOffline(true)
            await devices.mac.service.lock()
            try await devices.mac.service.unlock(recoveryKey: devices.key, newPassword: newPassword)
            try await devices.phone.service.changePassword(from: password, to: "password of the phone")
            devices.mac.cloud.setOffline(false)
            await devices.mac.sync()
        } else {
            await failSave(.before(.offline))
            _ = try await devices.mac.service.replaceRecoveryKey(password: password)
        }
        await devices.mac.restart()
        let shown = Mutex<[SealedSealStorage.KeyNotice?]>([])
        await cloud.setBeforeCall { [service = devices.mac.service] _ in
            guard shown.withLock({ $0.isEmpty }), let engine = await service.engine else { return }
            for await state in engine.states {
                shown.withLock { $0.append(state.keyNotice) }
                break
            }
        }
        try await devices.mac.service.unlock(password: isRefused ? newPassword : password)
        await devices.mac.sync()
        #expect(shown.withLock { $0.first } == (isRefused ? .refused : .unconfirmed))
        await devices.mac.waitForState { $0.phase == .idle && $0.keyNotice == (isRefused ? .refused : nil) }
    }

    // MARK: What the other device did

    /// Both devices know the same header when they start.
    @Test func laterOfTwoChangesIsRefused() async throws {
        let devices = try await devices()
        let (mac, phone) = (devices.mac, devices.phone)
        let isDone = Mutex(false)
        let results = Mutex<[Bool]>([])
        await cloud.setBeforeCall { [password] call in
            guard call.operation == .save,
                isDone.withLock({ done in
                    defer { done = true }; return !done
                })
            else {
                return
            }
            let isChanged: Void? = try? await phone.service.changePassword(from: password, to: "password of the phone")
            results.withLock { $0.append(isChanged != nil) }
        }
        await #expect(throws: VaultError.keysChangedElsewhere) {
            try await mac.service.changePassword(from: password, to: newPassword)
        }
        await cloud.setBeforeCall(nil)
        #expect(results.withLock { $0 } == [true])
        // The old password opens the vault, but does not decide about the keys any more.
        try await reopen(mac, password)
        await #expect(throws: VaultError.keysChangedElsewhere) {
            try await mac.service.replaceRecoveryKey(password: password)
        }
        try await mac.service.changePassword(from: "password of the phone", to: newPassword)
        await phone.sync()
        try await reopen(phone, newPassword)
    }

    private enum Damage: CaseIterable { case garbage, shortened, newer, foreign }

    private func damaged(_ damage: Damage) async throws -> Data {
        let header = try await headerInCloud()
        let text = try #require(String(bytes: await sealedHeader(), encoding: .utf8))
        let part = header.wrappedByPassword.base64EncodedString().replacing("/", with: "\\/")
        switch damage {
        case .garbage: return Data("damaged".utf8)
        case .shortened: return Data(text.replacing(part, with: "AAAA").utf8)
        case .newer: return Data(text.replacing("\"version\":1", with: "\"version\":2").utf8)
        case .foreign:
            let other = TemporaryPlace()
            _ = try await StoredVaultService(root: other.root, hasher: FastHasher()).createVault(password: password)
            return try VaultStore.encoded(try #require(try VaultStore.storedHeader(at: other.root)))
        }
    }

    @Test(arguments: Damage.allCases)
    private func damagedHeaderInCloudLocksNobodyOut(_ damage: Damage) async throws {
        let devices = try await devices()
        let mac = devices.mac
        let header = try headers(mac).current
        let data = try await damaged(damage)
        let record = CloudRecord(name: SyncStore.headerName, sealed: data)
        for result in try await mac.cloud.save([record], in: .catalog, policy: .allKeys).values { _ = try result.get() }
        for device in [mac, devices.phone] {
            await device.sync()
            #expect(try headers(device).current == header)
            try await reopen(device, password)
        }
        switch damage {
        case .garbage, .shortened:
            await mac.waitForState { $0.keyNotice == .damagedInCloud }
            try await mac.service.changePassword(from: password, to: newPassword)
            await devices.phone.sync()
            for device in [mac, devices.phone] {
                try await reopen(device, newPassword)
                #expect(try headers(device).notice == nil)
            }
        case .newer:
            await mac.waitForState { $0.keyNotice == .newerVersion }
            await #expect(throws: VaultError.newerVersion) {
                try await mac.service.changePassword(from: password, to: newPassword)
            }
            #expect(try await sealedHeader() == data)
        case .foreign:
            await mac.waitForState { $0.pause == .otherVault }
            await #expect(throws: VaultError.cloud(code: 11)) {
                try await mac.service.changePassword(from: password, to: newPassword)
            }
            #expect(try await sealedHeader() == data)
        }
        await mac.service.lock()
        try await mac.service.unlock(recoveryKey: devices.key, newPassword: "the third password")
    }
}
