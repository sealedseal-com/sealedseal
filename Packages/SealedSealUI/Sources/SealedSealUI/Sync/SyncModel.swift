import Foundation
import Observation
import SealedSealCore

/// The state of the sync for the status bar and the settings, and what the user can do about it.
@MainActor @Observable
final class SyncModel {
    /// At most four changes a second reach the screen.
    static let refreshInterval = Duration.milliseconds(250)
    /// After a part of a file has arrived or was removed. A video brings one after another, and its status need not follow
    /// each of them.
    static let contentInterval = Duration.seconds(1)
    /// The measured time may also be that of a suspended app or a busy main actor, so the pause must have an end.
    static let longestInterval = Duration.seconds(10)

    /// How long after a check the vault is still called synchronized. While the app is open, iCloud is asked every 10
    /// seconds and every 20 to 30 seconds it is written down.
    static let checkValidity: TimeInterval = 60

    private(set) var state = SyncState()
    /// iCloud had nothing new less than `checkValidity` ago.
    private(set) var isCurrent = false
    @ObservationIgnored private var expiry: Task<Void, Never>?
    private(set) var isUnlocked = false
    /// Whether iCloud has a vault, while the open one is not synchronized. `nil` until it is known.
    private(set) var cloud: CloudVaultState?
    /// Turning the sync on or trying again.
    private(set) var isWorking = false
    private(set) var error: VaultError?
    /// `nil` until it is known.
    private(set) var keepsEverything: Bool?
    /// Whether large files are uploaded only over Wi-Fi. `nil` on a device without this setting and until it is known.
    private(set) var largeFilesWaitForWiFi: Bool?
    /// Files whose content is neither in iCloud nor complete here. Their names are readable data, so a lock forgets them.
    private(set) var missingFiles: [CatalogEntry] = []
    /// Tells once on this device that the app may be left during a large upload.
    private(set) var showsUploadHint = false
    /// Waits for the confirmation of the user.
    var decision: SyncDecision?

    /// Another device changed the catalog, or the vault began to synchronize. The next change waits until it returns.
    @ObservationIgnored var onCatalogChange: () async -> Void = {}
    /// Where the content of files is may have changed, but not the catalog. The next change waits until it returns.
    @ObservationIgnored var onProgress: () async -> Void = {}
    /// Content came to this device or left it.
    @ObservationIgnored var onContentMove: () -> Void = {}
    /// While files are being imported the app must stay open.
    @ObservationIgnored var isImporting: () -> Bool = { false }
    /// Tests replace it.
    @ObservationIgnored var now: () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored private let service: any VaultService
    @ObservationIgnored private let defaults: UserDefaults
    /// A large upload was added, but the system may not have all of it yet.
    @ObservationIgnored private var expectsHint = false

    private static let hintKey = "UploadHintWasShown"
    /// Less is usually sent before the user leaves the app.
    static let largeUpload: Int64 = 50_000_000

    init(
        service: any VaultService, defaults: UserDefaults = .standard,
        sleep: (@Sendable (Duration) async -> Void)? = nil
    ) {
        self.service = service
        self.defaults = defaults
        let sleep = sleep ?? { try? await Task.sleep(for: $0) }
        // The stream keeps only the newest state, so nothing piles up during the sleep.
        Task { [weak self, states = service.syncStates] in
            for await state in states {
                guard let shown = self?.state, let start = self?.now(), let change = self?.take(state) else { return }
                let hasMoved = (state.contentVersion, state.cacheVersion) != (shown.contentVersion, shown.cacheVersion)
                if hasMoved { self?.onContentMove() }
                switch change {
                case .none: break
                case .catalog: await self?.onCatalogChange()
                case .progress: await self?.onProgress()
                }
                await self?.offerUploadHint()
                // A large folder takes longer, and the vault must have time for other work.
                let interval = hasMoved ? Self.contentInterval : Self.refreshInterval
                let elapsed = (self?.now()).map { start.duration(to: $0) } ?? .zero
                await sleep(min(max(interval, elapsed * 4), Self.longestInterval))
            }
        }
    }

    private enum Change { case none, progress, catalog }

    private func take(_ new: SyncState) -> Change {
        guard new != state else { return .none }
        if new.checkedAt != state.checkedAt {
            noteCheck(at: new.checkedAt)
            state.checkedAt = new.checkedAt
            // Nothing to read again.
            guard new != state else { return .none }
        }
        let hasStarted = state.phase == .off && new.phase != .off
        let hasNewCatalog = new.catalogVersion > state.catalogVersion
        // The question may not apply any more.
        if new.pause != state.pause { decision = nil }
        if isUnlocked, new.transferRequests > state.transferRequests, new.waitingBytes > Self.largeUpload {
            expectsHint = !defaults.bool(forKey: Self.hintKey)
        }
        state = new
        return hasStarted || hasNewCatalog ? .catalog : .progress
    }

    /// The time passes also while nothing else happens, for example while the app is suspended.
    private func noteCheck(at date: Date?) {
        expiry?.cancel()
        let rest = date.map { Self.checkValidity - abs(Date().timeIntervalSince($0)) } ?? 0
        isCurrent = rest > 0
        guard isCurrent else { return }
        expiry = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(rest))) != nil, !Task.isCancelled else { return }
            self?.isCurrent = false
        }
    }

    /// Not before the system has everything: until then the app must stay open. Nor while a large file waits for Wi-Fi,
    /// because nobody knows whether the system will go on with that one by itself.
    private func offerUploadHint() async {
        guard expectsHint, state.isHandedOver, state.waitingForWiFi.isEmpty, state.pause == nil, !isImporting() else {
            return
        }
        // The state may be from before the last imported file.
        let wait = await service.largeFilesWaitForWiFi()
        guard await service.isUploadHandedOver(), expectsHint, !isImporting() else { return }
        largeFilesWaitForWiFi = wait
        (expectsHint, showsUploadHint) = (false, true)
    }

    func confirmUploadHint() {
        guard showsUploadHint else { return }
        showsUploadHint = false
        defaults.set(true, forKey: Self.hintKey)
    }

    /// `nil` for a vault that is not synchronized.
    var status: VaultSyncStatus? { VaultSyncStatus(state, isCurrent: isCurrent) }

    /// `.up` while the upload the status bar speaks of moves. It says nothing about downloads.
    var motion: TransferMotion? {
        guard isUnlocked else { return nil }
        switch status {
        case .uploading, .waitingChanges: break
        default: return nil
        }
        return state.transferring.isDisjoint(with: state.progress.keys) ? nil : .up
    }

    /// What to tell next to the password and the recovery key.
    var keyNotice: LocalizedStringResource? { state.keyNotice?.message }

    func vaultDidOpen() { isUnlocked = true }

    func vaultDidLock() {
        isUnlocked = false
        cloud = nil
        error = nil
        missingFiles = []
        decision = nil
        (expectsHint, showsUploadHint) = (false, false)
    }

    /// For the settings when they appear and when something they show may have changed.
    func refresh() async {
        guard isUnlocked else { return }
        keepsEverything = await service.keepsEverythingOnDevice()
        largeFilesWaitForWiFi = await service.largeFilesWaitForWiFi()
        let missing = try? await service.itemsWithMissingContent()
        guard isUnlocked else { return }
        if let missing { missingFiles = missing }
        guard status == nil else { return }
        await askCloud()
    }

    private func askCloud() async {
        let answer = (try? await service.cloudVault()) ?? .unknown
        // After a lock it is asked again.
        if isUnlocked { cloud = answer }
    }

    /// Connects the open vault with the account, unless iCloud already has another one: the connection is for good.
    func turnOn() async {
        await work {
            await askCloud()
            switch cloud {
            case .none?: try await service.startSync()
            case .unknown: throw VaultError.cloudUnavailable
            case .noAccount: throw VaultError.noCloudAccount
            case .found, nil: break
            }
        }
    }

    func tryAgain() async {
        await work { try await service.syncNow() }
    }

    func setKeepsEverything(_ keeps: Bool) async {
        await work { try await service.setKeepsEverythingOnDevice(keeps) }
        keepsEverything = await service.keepsEverythingOnDevice()
    }

    func setLargeFilesWaitForWiFi(_ wait: Bool) async {
        await service.setLargeFilesWaitForWiFi(wait)
        largeFilesWaitForWiFi = await service.largeFilesWaitForWiFi()
    }

    /// Counts first what the original account keeps and this device does not have.
    func askAboutAccount() async {
        await work {
            let count = try await service.incompleteFileCount()
            if isUnlocked, status == .otherAccount { decision = .useAccount(incompleteFiles: count) }
        }
    }

    func confirm(_ decision: SyncDecision) async {
        self.decision = nil
        await work {
            switch decision {
            case .uploadAgain: try await service.resolveRemovedVault(uploadAgain: true)
            case .keepOnDevice: try await service.resolveRemovedVault(uploadAgain: false)
            case .useAccount: try await service.useCurrentAccount()
            }
        }
    }

    private func work(_ action: () async throws -> Void) async {
        guard isUnlocked, !isWorking else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do { try await action() } catch {
            // After a lock there is nobody to tell.
            if isUnlocked { self.error = VaultError(error) }
        }
    }
}
