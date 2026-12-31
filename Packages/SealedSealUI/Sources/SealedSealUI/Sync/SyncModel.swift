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

    private(set) var state = SyncState()
    private(set) var isUnlocked = false
    /// Whether iCloud has a vault, while the open one is not synchronized. `nil` until it is known.
    private(set) var cloud: CloudVaultState?
    /// Turning the sync on or trying again.
    private(set) var isWorking = false
    private(set) var error: VaultError?
    /// `nil` until it is known.
    private(set) var keepsEverything: Bool?
    /// Files whose content is neither in iCloud nor complete here. Their names are readable data, so a lock forgets them.
    private(set) var missingFiles: [CatalogEntry] = []
    /// Waits for the confirmation of the user.
    var decision: SyncDecision?

    /// Another device changed the catalog, or the vault began to synchronize. The next change waits until it returns.
    @ObservationIgnored var onCatalogChange: () async -> Void = {}
    /// Where the content of files is may have changed, but not the catalog. The next change waits until it returns.
    @ObservationIgnored var onProgress: () async -> Void = {}
    /// Content came to this device or left it.
    @ObservationIgnored var onContentMove: () -> Void = {}
    @ObservationIgnored private let service: any VaultService

    init(
        service: any VaultService,
        sleep: (@Sendable (Duration) async -> Void)? = nil
    ) {
        self.service = service
        let sleep = sleep ?? { try? await Task.sleep(for: $0) }
        // The stream keeps only the newest state, so nothing piles up during the sleep.
        Task { [weak self, states = service.syncStates] in
            for await state in states {
                guard let shown = self?.state, let change = self?.take(state) else { return }
                let hasMoved = (state.contentVersion, state.cacheVersion) != (shown.contentVersion, shown.cacheVersion)
                let start = ContinuousClock.now
                if hasMoved { self?.onContentMove() }
                switch change {
                case .none: break
                case .catalog: await self?.onCatalogChange()
                case .progress: await self?.onProgress()
                }
                // A large folder takes longer, and the vault must have time for other work.
                let interval = hasMoved ? Self.contentInterval : Self.refreshInterval
                await sleep(max(interval, start.duration(to: .now) * 4))
            }
        }
    }

    private enum Change { case none, progress, catalog }

    private func take(_ new: SyncState) -> Change {
        guard new != state else { return .none }
        let hasStarted = state.phase == .off && new.phase != .off
        let hasNewCatalog = new.catalogVersion > state.catalogVersion
        // The question may not apply any more.
        if new.pause != state.pause { decision = nil }
        state = new
        return hasStarted || hasNewCatalog ? .catalog : .progress
    }

    /// `nil` for a vault that is not synchronized.
    var status: VaultSyncStatus? { VaultSyncStatus(state) }

    /// `.up` while the upload the status bar speaks of moves. It says nothing about downloads.
    var motion: TransferMotion? {
        guard isUnlocked, case .uploading = status else { return nil }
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
    }

    /// For the settings when they appear and when something they show may have changed.
    func refresh() async {
        guard isUnlocked else { return }
        keepsEverything = await service.keepsEverythingOnDevice()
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
