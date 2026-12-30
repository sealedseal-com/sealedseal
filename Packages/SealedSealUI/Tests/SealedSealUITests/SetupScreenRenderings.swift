#if os(macOS)
import AppKit
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Images of the screens for a visual check; see `OffscreenRenderer`.
@MainActor @Suite(.enabled(if: OffscreenRenderer.directory != nil))
struct SetupScreenRenderings {
    @Test func setupScreens() async throws {
        let service = InMemoryVaultService()
        let model = AppModel(service: service)
        await model.start()
        let view = RootView(model: model)
        try await OffscreenRenderer.render(view, named: "1-setup")
        guard case .setup(let setup) = model.phase else { return }
        setup.newPassword.password = "made up password"
        setup.newPassword.confirmation = "different"
        try await OffscreenRenderer.render(view, named: "2-setup-different")
        setup.newPassword.confirmation = "made up password"
        await setup.submit()
        try await OffscreenRenderer.render(view, named: "3-recovery-key")
        guard case .recoveryKey(let recoveryKey) = model.phase else { return }
        recoveryKey.isWrittenDown = true
        recoveryKey.confirm()
        try await OffscreenRenderer.render(view, named: "4-unlocked")
    }

    /// In the smallest window, with the message about the copy.
    @Test func copiedRecoveryKey() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let key = try #require(RecoveryKeyCode(rawBytes: Data(0..<32)))
        let clipboard = RecoveryKeyClipboard(pasteboard: pasteboard, center: NotificationCenter())
        let recoveryKey = RecoveryKeyModel(key: key, clipboard: clipboard) {}
        let size = CGSize(width: 860, height: 720)
        recoveryKey.copy()
        try await OffscreenRenderer.render(RecoveryKeyView(model: recoveryKey), named: "7-copied", size: size)
    }

    @Test func joiningScreens() async throws {
        let service = InMemoryVaultService()
        await service.setCloudVault(.unknown)
        let model = AppModel(service: service)
        await model.start()
        let view = RootView(model: model)
        try await OffscreenRenderer.render(view, named: "8-cloud-unknown")
        await service.setCloudVault(.found, password: "made up password")
        await model.start()
        guard case .join(let join) = model.phase else { return }
        join.password = "wrong"
        await join.submit()
        try await OffscreenRenderer.render(view, named: "9-join")
    }

    @Test func unlockScreens() async throws {
        let model = AppModel(service: InMemoryVaultService(password: "made up password"))
        await model.start()
        let view = RootView(model: model)
        guard case .locked(let unlock) = model.phase else { return }
        unlock.password = "wrong"
        await unlock.submit()
        try await OffscreenRenderer.render(view, named: "5-locked")
        unlock.forgotPassword()
        guard case .recovery(let recovery) = model.phase else { return }
        recovery.keyText = String(repeating: "7KQ2-", count: 14)
        recovery.newPassword.password = "another password"
        recovery.newPassword.confirmation = "another password"
        await recovery.submit()
        try await OffscreenRenderer.render(view, named: "6-recovery", size: CGSize(width: 860, height: 640))
    }
}
#endif
