import Foundation
import Observation

/// The state of the sync for the status bar and the settings, and what the user can do about it.
@MainActor @Observable
final class SyncModel {
    /// At most four changes a second reach the screen.
    static let refreshInterval = Duration.milliseconds(250)

    private(set) var state = SyncState()
    private(set) var isUnlocked = false
    /// Whether iCloud has a vault, while the open one is not synchronized. `nil` until it is known.
    private(set) var cloud: CloudVaultState?
    /// Turning the sync on or trying again.
    private(set) var isWorking = false
    private(set) var error: VaultError?
    /// `nil` until it is known.
    private(set) var keepsEverything: Bool?

    /// Another device changed the catalog. The next change waits until it returns.
    @ObservationIgnored var onCatalogChange: () async -> Void = {}
    @ObservationIgnored private let service: any VaultService

    init(
        service: any VaultService,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.service = service
        // The stream keeps only the newest state, so nothing piles up during the sleep.
        Task { [weak self, states = service.syncStates] in
            for await state in states {
                guard let changed = self?.take(state) else { return }
                if changed { await self?.onCatalogChange() }
                await sleep(Self.refreshInterval)
            }
        }
    }

    /// Returns whether the catalog has changed.
    private func take(_ new: SyncState) -> Bool {
        let hasNewCatalog = new.catalogVersion > state.catalogVersion
        if new != state { state = new }
        return hasNewCatalog
    }

    /// `nil` for a vault that is not synchronized.
    var status: VaultSyncStatus? { VaultSyncStatus(state) }

    func vaultDidOpen() { isUnlocked = true }

    func vaultDidLock() {
        isUnlocked = false
        cloud = nil
        error = nil
    }

    /// For the settings when they appear.
    func refresh() async {
        guard isUnlocked else { return }
        keepsEverything = await service.keepsEverythingOnDevice()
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
