import Foundation
import SealedSealCore

/// The headers this device has. `current` is the last one known to open the vault here, and nothing that has not opened
/// the vault ever replaces it.
public struct StoredHeaders: Sendable, Equatable {
    /// What iCloud has instead of `current`.
    public enum Received: Sendable, Equatable {
        /// Changed on another device, or damaged in a way that only the password or the recovery key can tell.
        case unproven(VaultHeader)
        case damaged
        case newerVersion
    }

    public let current: VaultHeader
    /// A change made here that iCloud has not confirmed. It opens the vault.
    public let pending: VaultHeader?
    public let received: Received?
    /// From the first cycle on the header may be in iCloud, so it cannot be changed only on this device.
    public let isSynchronized: Bool
    /// The app ended before the user confirmed that a new recovery key is saved, or that key is not valid.
    public let isRecoveryKeyUnseen: Bool
    /// iCloud had another change when the last one made here arrived.
    public let isChangeRefused: Bool

    public var notice: KeyNotice? {
        if pending != nil { return .unconfirmed }
        if isChangeRefused { return .refused }
        return switch received {
        case .unproven: .changedElsewhere
        case .damaged: .damagedInCloud
        case .newerVersion: .newerVersion
        case nil: nil
        }
    }
}

/// What the user should know about the password and the recovery key.
public enum KeyNotice: Sendable {
    /// The change made here may not be in iCloud yet, so the old password and recovery key must be kept.
    case unconfirmed
    /// The change made here is not valid, the one made on another device is.
    case refused
    case changedElsewhere
    /// A change of the password or of the recovery key repairs it.
    case damagedInCloud
    case newerVersion
}

/// The values of `recovery_key_unseen`. Only `new` goes away with the change that made it.
private enum UnseenKey {
    static let new = Data([1])
    /// There already was a mark before the change.
    static let earlier = Data([2])
    /// The last key is not valid, so confirming it does not help.
    static let invalid = Data([3])
}

/// What to do after iCloud told which header it has.
public enum HeaderStep: Sendable, Equatable {
    case done
    /// Save this one in place of the one it told.
    case send(Data)
    /// Something changed during the request, so ask again.
    case askAgain
}

private enum Key {
    static let header = "header"
    static let pending = "pending_header"
    /// The versions in iCloud that the pending header may replace, as JSON.
    static let replaceable = "pending_base"
    static let received = "received_header"
    /// A header arrived with other changes and has not been looked at.
    static let waits = "header_waits"
    static let unseen = "recovery_key_unseen"
    static let refused = "key_change_refused"
}

extension Database {
    fileprivate func meta(_ key: String) throws -> Data? {
        SyncStore.data(try rows("SELECT value FROM meta WHERE key = ?", [.text(key)]).first?.first)
    }

    /// `nil` removes the value.
    fileprivate func setMeta(_ value: Data?, _ key: String) throws {
        if let value {
            try run("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", [.text(key), .blob(value)])
        } else {
            try run("DELETE FROM meta WHERE key = ?", [.text(key)])
        }
    }
}

// MARK: - The device

extension VaultStore {
    /// `nil` when there is no vault. Needs no key.
    public static func storedHeaders(at root: URL) throws -> StoredHeaders? {
        guard try storedHeader(at: root) != nil else { return nil }
        let database = try openDatabase(at: root)
        defer { database.close() }
        return try headers(in: database)
    }

    static func headers(in database: Database) throws -> StoredHeaders {
        guard let current = try header(in: database) else { throw StorageError.vaultNotFound }
        return StoredHeaders(
            current: current, pending: try database.meta(Key.pending).map(decoded),
            received: try database.meta(Key.received).map { try examined($0, known: [current]) },
            isSynchronized: try isHeaderSynchronized(in: database),
            isRecoveryKeyUnseen: try database.meta(Key.unseen) != nil,
            isChangeRefused: try database.meta(Key.refused) != nil)
    }

    private static func decoded(_ data: Data) throws -> VaultHeader {
        try JSONDecoder().decode(VaultHeader.self, from: data)
    }

    /// Everything that can be checked without the password. Throws `wrongVaultKey` for a header of another vault. Those
    /// in `known` were made here, so they count as they are.
    fileprivate static func examined(_ data: Data, known: [VaultHeader]) throws -> StoredHeaders.Received {
        let header: VaultHeader
        do { header = try decoded(data) } catch CoreError.unsupportedVersion { return .newerVersion } catch {
            return .damaged
        }
        guard known.contains(where: { $0.vaultID == header.vaultID }) else { throw StorageError.wrongVaultKey }
        return header.isVisiblyDamaged && !known.contains(header) ? .damaged : .unproven(header)
    }

    /// The oldest one first.
    fileprivate static func replaceable(in database: Database) throws -> [VaultHeader] {
        try database.meta(Key.replaceable).map { try JSONDecoder().decode([VaultHeader].self, from: $0) } ?? []
    }

    /// The first step of a change of a synchronized vault: nothing is sent before the new header is stored.
    ///
    /// `opened` is the header the new one was made from. If iCloud has another one meanwhile, the change is refused.
    /// `isValidHere` is for a forgotten password, which is replaced on this device at once.
    public func setPendingHeader(
        _ new: VaultHeader, replacing opened: VaultHeader, isValidHere: Bool = false, hasNewRecoveryKey: Bool = false
    ) throws {
        let database = try openDatabase()
        try database.transaction {
            let headers = try Self.headers(in: database)
            guard new.vaultID == headers.current.vaultID else { throw StorageError.wrongVaultKey }
            // The earlier change may be in iCloud or not.
            let replaceable = try Self.replaceable(in: database) + [headers.pending, opened].compactMap(\.self)
            try database.setMeta(try JSONEncoder().encode(replaceable), Key.replaceable)
            try database.setMeta(try Self.encoded(new), Key.pending)
            try database.setMeta(nil, Key.refused)
            if hasNewRecoveryKey {
                try database.setMeta(headers.isRecoveryKeyUnseen ? UnseenKey.earlier : UnseenKey.new, Key.unseen)
            }
            guard isValidHere else { return }
            try Self.store(new, in: database)
            if headers.received == .unproven(opened) { try database.setMeta(nil, Key.received) }
        }
    }

    /// The user has saved the new recovery key. Works also when the vault was locked meanwhile.
    public static func confirmRecoveryKey(at root: URL) throws {
        let database = try openDatabase(at: root)
        defer { database.close() }
        try database.transaction {
            // iCloud may have refused the key while the user was saving it.
            if try database.meta(Key.unseen) != UnseenKey.invalid { try database.setMeta(nil, Key.unseen) }
        }
    }

    /// To be called when the received header has opened the vault.
    public func acceptReceivedHeader(_ header: VaultHeader) throws {
        let database = try openDatabase()
        try database.transaction {
            guard try Self.headers(in: database).received == .unproven(header) else { return }
            try Self.store(header, in: database)
            try database.setMeta(nil, Key.received)
            try database.setMeta(nil, Key.refused)
        }
    }
}

// MARK: - iCloud

extension SyncStore {
    public func headers() throws -> StoredHeaders { try VaultStore.headers(in: database) }

    /// Whether iCloud must be asked for its header.
    public func needsHeaderCheck() throws -> Bool {
        try !database.rows(
            "SELECT 1 FROM meta WHERE key IN (?, ?) UNION ALL SELECT 1 FROM outbox WHERE kind = 'header'",
            [.text(Key.pending), .text(Key.waits)]
        ).isEmpty
    }

    /// In the transaction that stores the page. A page may be older than what this device has already sent, so nothing
    /// is concluded from its header.
    func noteReceivedHeader(_ data: Data) throws {
        let headers = try VaultStore.headers(in: database)
        let received = try VaultStore.examined(data, known: [headers.current])
        guard received != .unproven(headers.current) || headers.received != nil || headers.pending != nil else {
            return
        }
        try database.setMeta(Data(), Key.waits)
    }

    /// Compares the header in iCloud, `nil` when there is none, with those here. `seen` are those from before the request.
    public func takeCloudHeader(_ data: Data?, seen: StoredHeaders) throws -> HeaderStep {
        let step = try nextStep(data, seen: seen)
        if case .send(let header) = step {
            headerSends = (header, headerSends.header == header ? headerSends.count + 1 : 1)
        }
        return step
    }

    private func nextStep(_ data: Data?, seen: StoredHeaders) throws -> HeaderStep {
        try database.transaction {
            let headers = try VaultStore.headers(in: database)
            guard headers == seen else { return .askAgain }
            guard let data else { return .send(try VaultStore.encoded(headers.pending ?? headers.current)) }
            let found = try VaultStore.examined(data, known: [headers.current, headers.pending].compactMap(\.self))
            if let pending = headers.pending {
                if found == .unproven(pending) {
                    try VaultStore.store(pending, in: database)
                    for key in [Key.pending, Key.replaceable, Key.received] { try database.setMeta(nil, key) }
                    return try finishHeaderCheck()
                }
                let older = try VaultStore.replaceable(in: database)
                if found == .damaged || older.contains(where: { found == .unproven($0) }) {
                    return .send(try VaultStore.encoded(pending))
                }
                for key in [Key.pending, Key.replaceable] { try database.setMeta(nil, key) }
                try database.setMeta(Data(), Key.refused)
                // The recovery key the user got is not valid, so a new one is offered.
                if older.first?.wrappedByRecovery != pending.wrappedByRecovery {
                    try database.setMeta(UnseenKey.invalid, Key.unseen)
                }
            }
            try database.setMeta(found == .unproven(headers.current) ? nil : data, Key.received)
            return try finishHeaderCheck()
        }
    }

    private func finishHeaderCheck() throws -> HeaderStep {
        try database.setMeta(nil, Key.waits)
        try database.run("DELETE FROM outbox WHERE kind = 'header'")
        return .done
    }

    /// Takes the change back, unless it is resolved already or may be in iCloud. `refusedSends` is how many times the server
    /// refused to save it; anyone else who sent it may have succeeded without knowing.
    public func cancelPendingHeader(_ header: VaultHeader, refusedSends: Int) throws -> Bool {
        let sends = try headerSends.header == VaultStore.encoded(header) ? headerSends.count : 0
        guard sends == refusedSends else { return false }
        return try database.transaction {
            guard try VaultStore.headers(in: database).pending == header else { return false }
            for key in [Key.pending, Key.replaceable] { try database.setMeta(nil, key) }
            // A mark from an earlier change stays.
            if try database.meta(Key.unseen) == UnseenKey.new { try database.setMeta(nil, Key.unseen) }
            return true
        }
    }

    /// In the transaction that leaves iCloud by a decision of the user. A change made here is never lost: without iCloud
    /// it is valid at once, in another account it still waits to be sent.
    func leaveCloudHeader(for account: String?) throws {
        if account == nil {
            if let pending = try VaultStore.headers(in: database).pending {
                try VaultStore.store(pending, in: database)
            }
            return try forgetCloudHeader()
        }
        // The other devices changed it only in the old account.
        for key in [Key.received, Key.waits, Key.refused] { try database.setMeta(nil, key) }
    }

    /// In the transaction that makes the vault local again.
    func forgetCloudHeader() throws {
        for key in [Key.pending, Key.replaceable, Key.received, Key.waits, Key.refused] {
            try database.setMeta(nil, key)
        }
    }
}
