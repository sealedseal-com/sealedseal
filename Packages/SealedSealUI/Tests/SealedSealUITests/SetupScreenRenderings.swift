#if os(macOS)
import CoreGraphics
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
        let view = RootView(model: model, showsMemoryOnlyNotice: true)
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
