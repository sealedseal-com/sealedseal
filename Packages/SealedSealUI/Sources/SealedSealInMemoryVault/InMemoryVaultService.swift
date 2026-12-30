import Foundation
import SealedSealCore
import SealedSealUI
import Synchronization

/// A vault that lives only in memory, for tests and previews. It encrypts nothing and forgets everything on exit.
/// It follows the rules of the storage plan, so that view models tested against it work with the real vault.
public actor InMemoryVaultService: VaultService {
    public enum Operation: Hashable, Sendable {
        case vaultExists, createVault, unlock, cloud, biometrics, changeKeys, children, change, importFile, export,
            trash,
            openContent,
            read
    }

    private let chunkSize: Int
    private let now: @Sendable () -> Date
    private var password: String?
    private var recoveryKey: RecoveryKeyCode?
    private var isRecoveryPartDamaged = false
    private var isRecoveryKeyUnseen = false
    private var isUnlocked = false
    /// Grows with every lock, so that readers and imports from before it stay closed.
    private var session = 0
    private var entries: [FileID: CatalogEntry] = [:]
    private var contents: [FileID: Data] = [:]
    private var thumbnails: [FileID: Data] = [:]
    private var damagedChunks: [FileID: Set<Int>] = [:]
    private var states: [FileID: ItemState] = [:]
    /// How many first chunks of a file that is not whole are on the device.
    private var localChunks: [FileID: Int] = [:]
    private var pins: Set<FileID> = []
    private var isInCloud = false
    private var failures: [Operation: VaultError] = [:]
    private var biometrics = BiometricStatus.unavailable
    private var isHoldingPrompts = false
    private var promptWaiters: [CheckedContinuation<Void, Never>] = []
    /// How many prompts have appeared.
    public private(set) var promptCount = 0

    private var cloudState = CloudVaultState.noAccount
    private var cloudKeys: (password: String?, recoveryKey: RecoveryKeyCode?)
    private let syncing = Mutex((state: SyncState(), watchers: [AsyncStream<SyncState>.Continuation]()))

    /// With `password` the vault already exists and is locked.
    public init(
        password: String? = nil, chunkSize: Int = 1024, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.password = password
        self.chunkSize = chunkSize
        self.now = now
        recoveryKey = password == nil ? nil : Self.newRecoveryKey()
    }

    // MARK: Control from tests

    /// Every later call of the operation fails until `nil` is set. An import fails after half of its progress.
    public func setFailure(_ error: VaultError?, for operation: Operation) {
        failures[operation] = error
    }

    /// Also decides which chunks can be read: all, or none when the content is not on the device. In the states in between
    /// they are the first `localChunks`. A pin is set only by `setKeptOnDevice`.
    public func setState(_ state: ItemState, of id: FileID, localChunks: Int = 0) {
        states[id] = state
        self.localChunks[id] = localChunks
    }

    /// Files have no thumbnail until one is set.
    public func setThumbnail(_ thumbnail: Data?, of id: FileID) {
        thumbnails[id] = thumbnail
    }

    /// Reading any range that touches the chunk fails from now on.
    public func damageChunk(_ index: Int, of id: FileID) {
        damagedChunks[id, default: []].insert(index)
    }

    /// No recovery key opens the vault until it is replaced.
    public func damageRecoveryPart() { isRecoveryPartDamaged = true }

    /// As if the app had ended before the user confirmed a new recovery key.
    public func forgetConfirmation() { isRecoveryKeyUnseen = true }

    /// For `.found`, `password` and `recoveryKey` open the vault that is joined.
    public func setCloudVault(
        _ state: CloudVaultState, password: String? = nil, recoveryKey: RecoveryKeyCode? = nil
    ) {
        cloudState = state
        cloudKeys = (password, recoveryKey)
    }

    public nonisolated func setSyncState(_ state: SyncState) {
        syncing.withLock {
            $0.state = state
            for watcher in $0.watchers { watcher.yield(state) }
        }
    }

    public func setBiometrics(_ status: BiometricStatus) { biometrics = status }

    /// Prompts stay open until `answerPrompts` or a lock. Set a failure of `.biometrics` for another answer than success.
    public func holdPrompts() { isHoldingPrompts = true }

    public func answerPrompts() {
        isHoldingPrompts = false
        closePrompts()
    }

    public func currentRecoveryKey() -> RecoveryKeyCode? { recoveryKey }

    /// Adds a file without going through a file on disk.
    @discardableResult
    public func addFile(named name: String, content: Data, into parent: FileID? = nil) throws -> CatalogEntry {
        try checkUnlocked()
        let name = try Self.validatedName(name)
        guard let kind = CatalogCipher.kind(forFilename: name) else { throw VaultError.unsupportedType }
        try checkFolder(parent)
        let layout = ChunkLayout(chunkSize: chunkSize, plaintextLength: Int64(content.count))
        let entry = insert(name: availableName(for: name, in: parent), kind: kind, layout: layout, parent: parent)
        contents[entry.id] = content
        return entry
    }

    // MARK: Setup and lock

    public func vaultExists() throws -> Bool {
        try failIfAsked(.vaultExists)
        return password != nil
    }

    public func createVault(password: String) throws -> RecoveryKeyCode {
        try failIfAsked(.createVault)
        guard self.password == nil else { throw VaultError.vaultAlreadyExists }
        let key = Self.newRecoveryKey()
        self.password = password
        recoveryKey = key
        isUnlocked = true
        return key
    }

    public func unlock(password: String) throws {
        try failIfAsked(.unlock)
        guard let expected = self.password else { throw VaultError.vaultNotFound }
        guard password == expected else { throw VaultError.wrongPassword }
        isUnlocked = true
        forgetLostKey()
    }

    public func unlock(recoveryKey: RecoveryKeyCode, newPassword: String) throws {
        try failIfAsked(.unlock)
        guard password != nil else { throw VaultError.vaultNotFound }
        guard !isRecoveryPartDamaged else { throw VaultError.vaultDamaged }
        guard recoveryKey == self.recoveryKey else { throw VaultError.wrongRecoveryKey }
        password = newPassword
        isUnlocked = true
        forgetLostKey()
    }

    public func lock() {
        isUnlocked = false
        session += 1
        closePrompts()
    }

    // MARK: Keys

    public func changePassword(from current: String, to new: String) throws {
        try checkKeyChange(password: current)
        password = new
    }

    public func replaceRecoveryKey(password: String) throws -> RecoveryKeyCode {
        try checkKeyChange(password: password)
        let key = Self.newRecoveryKey()
        recoveryKey = key
        isRecoveryPartDamaged = false
        return key
    }

    public func needsNewRecoveryKey() throws -> Bool {
        try checkUnlocked()
        return isRecoveryPartDamaged || isRecoveryKeyUnseen
    }

    public func confirmRecoveryKey() { isRecoveryKeyUnseen = false }

    private func checkKeyChange(password: String) throws {
        try checkUnlocked()
        guard password == self.password else { throw VaultError.wrongPassword }
        try failIfAsked(.changeKeys)
    }

    // MARK: Biometrics

    public func biometricStatus() -> BiometricStatus { biometrics }

    public func turnOnBiometrics(password: String) throws {
        try checkKeyChange(password: password)
        guard biometrics.method != nil, biometrics.isReady else { throw VaultError.biometricsUnavailable }
        setBiometricKey(.on)
    }

    public func turnOffBiometrics() throws {
        try checkUnlocked()
        try failIfAsked(.changeKeys)
        setBiometricKey(.off)
    }

    public func unlockWithBiometrics(reason: String) async throws {
        if case .lost(let loss) = biometrics.key { throw VaultError.biometricKeyLost(loss) }
        guard biometrics.canUnlock else { throw VaultError.biometricsUnavailable }
        promptCount += 1
        let startedIn = session
        if isHoldingPrompts { await withCheckedContinuation { promptWaiters.append($0) } }
        guard session == startedIn else { throw VaultError.locked }
        do { try failIfAsked(.biometrics) } catch VaultError.biometricKeyLost(let loss) {
            setBiometricKey(.lost(loss))
            throw VaultError.biometricKeyLost(loss)
        }
        isUnlocked = true
    }

    private func setBiometricKey(_ key: BiometricStatus.Key) {
        biometrics = BiometricStatus(method: biometrics.method, isReady: biometrics.isReady, key: key)
    }

    private func forgetLostKey() {
        if case .lost = biometrics.key { setBiometricKey(.off) }
    }

    private func closePrompts() {
        promptWaiters.forEach { $0.resume() }
        promptWaiters = []
    }

    // MARK: Browsing

    public func item(_ id: FileID) throws -> CatalogEntry {
        try checkUnlocked()
        guard let entry = entries[id] else { throw VaultError.itemNotFound }
        return entry
    }

    public func children(of folder: FileID?) throws -> [CatalogEntry] {
        try failIfAsked(.children)
        try checkUnlocked()
        if let folder, try item(folder).kind != .folder { throw VaultError.notAFolder }
        return entries.values.filter { $0.parentID == folder && $0.trashedAt == nil }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func path(to id: FileID) throws -> [CatalogEntry] {
        _ = try item(id)
        return ancestors(of: id).reversed()
    }

    public func status(of id: FileID) throws -> ItemStatus {
        _ = try item(id)
        return ItemStatus(state: states[id] ?? .onDevice, pin: pinState(of: id))
    }

    /// Turned on, it downloads the content at once.
    public func setKeptOnDevice(_ isKept: Bool, _ id: FileID) throws -> Int {
        try failIfAsked(.change)
        let isFolder = try item(id).kind == .folder
        let files = contents.keys.filter { file in file == id || ancestors(of: file).contains { $0.id == id } }
        guard !isKept else {
            pins.insert(id)
            for file in files where [.inCloudOnly, .partial].contains(states[file]) { states[file] = .onDevice }
            return 0
        }
        if !pins.contains(id), case .byFolder(let folder) = pinState(of: id) { throw VaultError.pinnedByFolder(folder) }
        let isPinned = pins.remove(id) != nil
        var stayingCount = 0
        for file in files where pinState(of: file) == .none {
            switch states[file] ?? .onDevice {
            case .onDevice, .partial, .downloading: states[file] = .inCloudOnly
            case .inCloudOnly, .notUploadedYet: break
            case .missing where localChunkCount(of: file) == 0: break
            case .missing, .uploading, .waitingForUpload, .onlyOnThisDevice:
                guard isFolder else {
                    if isPinned { pins.insert(id) }
                    throw VaultError.notInCloudYet(files: 1)
                }
                if !isInTrash(file) { stayingCount += 1 }
            }
        }
        return stayingCount
    }

    private func pinState(of id: FileID) -> PinState {
        guard !isInTrash(id) else { return .none }
        if let folder = ancestors(of: id).first(where: { pins.contains($0.id) }) { return .byFolder(folder.id) }
        return pins.contains(id) ? .own : .none
    }

    public func usage() throws -> StorageUsage {
        try checkUnlocked()
        var usage = (vault: Int64(0), local: Int64(0))
        for (id, content) in contents {
            let size = Int64(content.count)
            usage.vault += size
            usage.local += min(size, Int64(localChunkCount(of: id)) * Int64(chunkSize))
        }
        return StorageUsage(vaultBytes: usage.vault, localBytes: usage.local)
    }

    public func thumbnail(of id: FileID) throws -> Data? {
        try checkUnlocked()
        return thumbnails[id]
    }

    // MARK: Changes

    public func createFolder(named name: String, in parent: FileID?) throws -> CatalogEntry {
        try failIfAsked(.change)
        try checkUnlocked()
        let name = try Self.validatedName(name)
        try checkFolder(parent)
        return insert(name: availableName(for: name, in: parent), kind: .folder, layout: nil, parent: parent)
    }

    public func rename(_ id: FileID, to name: String) throws -> CatalogEntry {
        try failIfAsked(.change)
        let name = try Self.validatedName(name)
        return try update(id) { $0.name = name }
    }

    public func move(_ id: FileID, into parent: FileID?) throws -> CatalogEntry {
        try failIfAsked(.change)
        _ = try item(id)
        try checkFolder(parent)
        if let parent, parent == id || ancestors(of: parent).contains(where: { $0.id == id }) {
            throw VaultError.wouldCreateCycle
        }
        return try update(id) { $0.parentID = parent }
    }

    public func importFile(
        at source: URL, into parent: FileID?, progress: @escaping @Sendable (ImportStep) -> Void
    ) async throws -> CatalogEntry {
        try checkUnlocked()
        try checkFolder(parent)
        let startedIn = session
        guard CatalogCipher.kind(forFilename: source.lastPathComponent) != nil else {
            throw VaultError.unsupportedType
        }
        let values = try? source.resourceValues(forKeys: [.isRegularFileKey])
        guard values?.isRegularFile != false else { throw VaultError.notARegularFile }
        progress(.encrypting(0))
        guard let content = try? Data(contentsOf: source) else { throw VaultError.sourceUnreadable }
        for step in 1...4 {
            // Lets other calls run in between, as a real import does.
            await Task.yield()
            try Task.checkCancellation()
            guard session == startedIn else { throw VaultError.locked }
            if step == 3 { try failIfAsked(.importFile) }
            progress(.encrypting(Double(step) / 4))
        }
        return try addFile(named: source.lastPathComponent, content: content, into: parent)
    }

    public func export(_ id: FileID, to target: URL) throws {
        try failIfAsked(.export)
        let entry = try item(id)
        let content = try content(of: entry, in: 0..<(entry.layout?.plaintextLength ?? 0))
        do { try content.write(to: target, options: .atomic) } catch { throw VaultError.exportFailed }
    }

    // MARK: Content

    public func openContent(_ id: FileID) throws -> any ContentReader {
        try failIfAsked(.openContent)
        let entry = try item(id)
        guard contents[id] != nil else { throw VaultError.itemNotFound }
        return InMemoryContentReader(entry: entry, service: self, session: session)
    }

    fileprivate func read(_ range: Range<Int64>, of entry: CatalogEntry, session: Int) throws -> Data {
        guard isUnlocked, session == self.session else { throw VaultError.locked }
        try failIfAsked(.read)
        return try content(of: entry, in: range)
    }

    /// Refuses a range that touches a chunk which is not on the device or is damaged.
    private func content(of entry: CatalogEntry, in range: Range<Int64>) throws -> Data {
        guard let content = contents[entry.id], let layout = entry.layout else { throw VaultError.itemNotFound }
        guard range.lowerBound >= 0, range.upperBound <= Int64(content.count) else { throw VaultError.invalidRange }
        guard !range.isEmpty else { return Data() }
        let chunks = layout.chunkIndex(forOffset: range.lowerBound)...layout.chunkIndex(forOffset: range.upperBound - 1)
        guard chunks.upperBound < localChunkCount(of: entry.id) else { throw VaultError.contentNotLocal }
        if let damaged = damagedChunks[entry.id]?.filter(chunks.contains).min() {
            throw VaultError.contentDamaged(chunk: damaged)
        }
        return content.subdata(in: Int(range.lowerBound)..<Int(range.upperBound))
    }

    // MARK: Rules

    private static func newRecoveryKey() -> RecoveryKeyCode {
        guard let key = RecoveryKeyCode(rawBytes: Data((0..<32).map { _ in UInt8.random(in: 0...255) })) else {
            preconditionFailure("A recovery key has 32 bytes")
        }
        return key
    }

    private static func validatedName(_ name: String) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0"),
            name.utf8.count <= 255
        else { throw VaultError.invalidName }
        return name
    }

    private func localChunkCount(of id: FileID) -> Int {
        switch states[id] {
        case .onDevice, .onlyOnThisDevice, .waitingForUpload, .uploading, nil: entries[id]?.layout?.chunkCount ?? 0
        case .partial, .downloading, .missing: localChunks[id] ?? 0
        case .inCloudOnly, .notUploadedYet: 0
        }
    }

    private func failIfAsked(_ operation: Operation) throws {
        if let error = failures[operation] { throw error }
    }

    private func checkUnlocked() throws {
        guard isUnlocked else { throw VaultError.locked }
    }

    private func checkFolder(_ id: FileID?) throws {
        guard let id else { return }
        guard try item(id).kind == .folder else { throw VaultError.notAFolder }
        guard !isInTrash(id) else { throw VaultError.itemNotFound }
    }

    private func isInTrash(_ id: FileID) -> Bool {
        guard let entry = entries[id] else { return true }
        return entry.trashedAt != nil || ancestors(of: id).contains { $0.trashedAt != nil }
    }

    /// Nearest first.
    private func ancestors(of id: FileID) -> [CatalogEntry] {
        var result: [CatalogEntry] = []
        var parent = entries[id]?.parentID
        while let current = parent, let entry = entries[current] {
            result.append(entry)
            parent = entry.parentID
        }
        return result
    }

    private func availableName(for name: String, in parent: FileID?) -> String {
        let used = Set(
            entries.values.filter { $0.parentID == parent && $0.trashedAt == nil }
                .map { $0.name.precomposedStringWithCanonicalMapping.lowercased() })
        let base = (name as NSString).deletingPathExtension
        let suffix = String(name.dropFirst(base.count))
        var candidate = name
        var number = 2
        while used.contains(candidate.precomposedStringWithCanonicalMapping.lowercased()) {
            candidate = "\(base) \(number)\(suffix)"
            number += 1
        }
        return candidate
    }

    private func insert(name: String, kind: EntryKind, layout: ChunkLayout?, parent: FileID?) -> CatalogEntry {
        let date = now()
        let entry = CatalogEntry(
            id: FileID(), parentID: parent, name: name, kind: kind, layout: layout, createdAt: date, modifiedAt: date)
        entries[entry.id] = entry
        return entry
    }

    private func update(_ id: FileID, _ change: (inout CatalogEntry) -> Void) throws -> CatalogEntry {
        var entry = try item(id)
        change(&entry)
        entry.modifiedAt = now()
        entries[id] = entry
        return entry
    }
}

// MARK: Sync

extension InMemoryVaultService {
    /// A new vault does not synchronize. States that need iCloud can be set also then.
    public func setSynchronized(_ isSynchronized: Bool) { isInCloud = isSynchronized }

    public func isSynchronized() throws -> Bool {
        try checkUnlocked()
        return isInCloud
    }
}

private struct InMemoryContentReader: ContentReader {
    let entry: CatalogEntry
    let service: InMemoryVaultService
    let session: Int

    func read(_ range: Range<Int64>) async throws -> Data {
        try await service.read(range, of: entry, session: session)
    }
}

// MARK: - iCloud

extension InMemoryVaultService {
    public func cloudVault() throws -> CloudVaultState {
        try failIfAsked(.cloud)
        return cloudState
    }

    public func joinVault(password: String) throws {
        try checkCanJoin()
        guard password == cloudKeys.password else { throw VaultError.wrongPassword }
        finishJoining(password: password)
    }

    public func joinVault(recoveryKey: RecoveryKeyCode, newPassword: String) throws {
        try checkCanJoin()
        guard recoveryKey == cloudKeys.recoveryKey else { throw VaultError.wrongRecoveryKey }
        finishJoining(password: newPassword)
    }

    public func startSync() throws {
        try checkUnlocked()
        try failIfAsked(.cloud)
        guard cloudState != .noAccount else { throw VaultError.noCloudAccount }
        startSyncing()
    }

    public nonisolated var syncStates: AsyncStream<SyncState> {
        let (stream, continuation) = AsyncStream<SyncState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        syncing.withLock {
            continuation.yield($0.state)
            $0.watchers.append(continuation)
        }
        return stream
    }

    private func checkCanJoin() throws {
        try failIfAsked(.cloud)
        guard password == nil else { throw VaultError.vaultAlreadyExists }
        switch cloudState {
        case .none: throw VaultError.cloudVaultNotFound
        case .unknown: throw VaultError.cloudUnavailable
        case .noAccount: throw VaultError.noCloudAccount
        case .found: break
        }
    }

    private func finishJoining(password: String) {
        self.password = password
        recoveryKey = cloudKeys.recoveryKey
        isUnlocked = true
        startSyncing()
    }

    private func startSyncing() {
        var state = syncing.withLock { $0.state }
        state.phase = .idle
        setSyncState(state)
    }
}

// MARK: - Trash

extension InMemoryVaultService {
    public func moveToTrash(_ id: FileID) throws {
        try failIfAsked(.trash)
        guard try item(id).trashedAt == nil else { return }
        let date = now()
        _ = try update(id) { $0.trashedAt = date }
    }

    public func trash() throws -> [CatalogEntry] {
        try failIfAsked(.trash)
        try checkUnlocked()
        return entries.values.filter { $0.trashedAt != nil }
            .sorted { ($0.trashedAt ?? .distantPast) > ($1.trashedAt ?? .distantPast) }
    }

    public func restore(_ id: FileID) throws -> CatalogEntry {
        try failIfAsked(.trash)
        let entry = try item(id)
        guard entry.trashedAt != nil else { throw VaultError.itemNotFound }
        let parent = entry.parentID.flatMap { isInTrash($0) ? nil : $0 }
        return try update(id) {
            $0.trashedAt = nil
            $0.parentID = parent
        }
    }

    public func deletePermanently(_ id: FileID) throws {
        try failIfAsked(.trash)
        guard try item(id).trashedAt != nil else { throw VaultError.itemNotFound }
        let removed = entries.keys.filter { key in key == id || ancestors(of: key).contains { $0.id == id } }
        for key in removed {
            entries[key] = nil
            contents[key] = nil
            states[key] = nil
            localChunks[key] = nil
            pins.remove(key)
            thumbnails[key] = nil
            damagedChunks[key] = nil
        }
    }
}
