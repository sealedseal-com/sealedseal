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
        ("last-checked", state { $0.checkedAt = Date(timeIntervalSince1970: 1_800_000_000) }),
        ("unreadable", state { ($0.unreadableItems, $0.lacksNotifications) = (2, true) }),
        ("full", state { $0.pause = .storageFull }),
        ("device-full", state { $0.pause = .deviceFull }),
        ("other-account", state { $0.pause = .otherAccount }),
        ("removed", state { $0.pause = .removedFromCloud }),
    ]

    private static func state(_ change: (inout SyncState) -> Void) -> SyncState {
        var state = SyncState()
        (state.phase, state.checkedAt) = (.idle, Date())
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

    /// The files with missing content are listed also in a vault that is only on this device.
    @Test func decisions() async throws {
        for (name, pause) in [
            ("removed", SyncState.Pause.removedFromCloud), ("account", .otherAccount), ("local", nil),
        ] {
            let service = InMemoryVaultService(password: "made up password")
            let model = try await unlocked(service)
            for number in 1...3 {
                let file = try await service.addFile(named: "Made up \(number).pdf", content: Data("a".utf8))
                await service.setState(.missing, of: file.id)
            }
            let state = pause.map { pause in Self.state { $0.pause = pause } } ?? SyncState()
            service.setSyncState(state)
            await model.sync.refresh()
            let isReady = { model.sync.state == state && model.sync.missingFiles.count == 3 }
            try await OffscreenRenderer.render(
                SettingsView(model: model, autoLock: AutoLock {}), named: "decision-settings-\(name)",
                size: CGSize(width: 460, height: 860), when: isReady)
            model.openSettings()
            for isLarge in [false, true] {
                try await OffscreenRenderer.render(
                    phone(RootView(model: model), isLarge: isLarge),
                    named: "decision-iphone-\(name)\(isLarge ? "-large" : "")",
                    size: CGSize(width: isLarge ? 150 : 300, height: 1000), languages: ["cs"], when: isReady)
            }
        }
        for count in [3, 40] {
            let list = MissingFilesView(files: (1...count).map { "Made up \($0).pdf" }, isExpanded: true)
            try await OffscreenRenderer.render(
                VStack(alignment: .leading, spacing: 12) { list }.padding(20).background(Theme.Colors.background)
                    .foregroundStyle(Theme.Colors.textPrimary),
                named: "decision-files-\(count)", size: CGSize(width: 404, height: 320))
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
