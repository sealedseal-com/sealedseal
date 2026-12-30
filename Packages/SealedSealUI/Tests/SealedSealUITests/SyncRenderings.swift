#if os(macOS)
import Foundation
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// Images of the state of the sync; see `OffscreenRenderer`.
@MainActor @Suite(.enabled(if: OffscreenRenderer.directory != nil))
struct SyncRenderings {
    private static let states: [(name: String, state: SyncState)] = [
        ("synchronized", state { _ in }),
        ("uploading", state { $0.waitingBytes = 1_200_000_000 }),
        ("changes", state { $0.waitingChanges = 3 }),
        ("full", state { $0.pause = .storageFull }),
        ("device-full", state { $0.pause = .deviceFull }),
        ("other-account", state { $0.pause = .otherAccount }),
    ]

    private static func state(_ change: (inout SyncState) -> Void) -> SyncState {
        var state = SyncState()
        state.phase = .idle
        change(&state)
        return state
    }

    private func unlocked(_ service: InMemoryVaultService) async throws -> AppModel {
        let model = AppModel(service: service)
        await model.start()
        if case .locked(let unlock) = model.phase {
            unlock.password = "made up password"
            await unlock.submit()
        }
        await model.sync.refresh()
        return model
    }

    private func phone(_ view: some View, isLarge: Bool = false) -> some View {
        view.environment(\.isTouch, true).environment(\.isNarrow, true).environment(\.horizontalSizeClass, .compact)
            .environment(\.dynamicTypeSize, isLarge ? .accessibility5 : .large)
    }

    @Test func settingsBeforeSync() async throws {
        for (name, cloud) in [("offer", CloudVaultState.none), ("other-vault", .found)] {
            let service = InMemoryVaultService(password: "made up password")
            await service.setCloudVault(cloud)
            let model = try await unlocked(service)
            try await OffscreenRenderer.render(
                SettingsView(model: model, autoLock: AutoLock {}), named: "sync-settings-\(name)",
                size: CGSize(width: 460, height: 720))
            model.openSettings()
            try await OffscreenRenderer.render(
                phone(RootView(model: model)), named: "sync-iphone-settings-\(name)",
                size: CGSize(width: 300, height: 640), languages: ["cs"])
        }
    }

    @Test func states() async throws {
        let service = InMemoryVaultService(password: "made up password")
        let model = try await unlocked(service)
        for (name, state) in Self.states {
            service.setSyncState(state)
            let isReady = { model.sync.state == state }
            try await OffscreenRenderer.render(
                RootView(model: model).environment(AutoLock {}), named: "sync-main-\(name)",
                size: CGSize(width: 860, height: 720), when: isReady)
            try await OffscreenRenderer.render(
                SettingsView(model: model, autoLock: AutoLock {}), named: "sync-settings-\(name)",
                size: CGSize(width: 460, height: 720), languages: ["cs"])
            try await OffscreenRenderer.render(
                phone(RootView(model: model)), named: "sync-iphone-\(name)", size: CGSize(width: 300, height: 640),
                languages: ["cs"])
            try await OffscreenRenderer.render(
                phone(RootView(model: model), isLarge: true), named: "sync-large-text-\(name)",
                size: CGSize(width: 130, height: 640), languages: ["cs"])
        }
    }
}
#endif
