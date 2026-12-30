#if os(macOS)
import AppKit
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// What the user must know about a change of the password or of the recovery key.
@MainActor @Suite(.timeLimit(.minutes(1))) struct KeyNoticeTests {
    private struct WrongScreen: Error {}

    private let password = "correct horse battery"

    private func unlockedModel(_ service: InMemoryVaultService) async throws -> AppModel {
        let model = AppModel(service: service)
        await model.start()
        guard case .locked(let unlock) = model.phase else { throw WrongScreen() }
        unlock.password = password
        await unlock.submit()
        return model
    }

    private func show(_ notice: SyncState.KeyNotice?, _ service: InMemoryVaultService, in model: AppModel) async {
        var state = SyncState()
        (state.phase, state.keyNotice) = (.idle, notice)
        service.setSyncState(state)
        for await isShown in Observations({ model.sync.state == state }) where isShown { return }
    }

    private func height(_ view: some View) -> CGFloat {
        NSHostingView(rootView: view.environment(\.locale, Locale(identifier: "cs")).frame(width: 404)).fittingSize
            .height
    }

    @Test(arguments: [SyncState.KeyNotice.unconfirmed, .refused])
    func noticeIsInSettingsAndNextToNewKey(notice: SyncState.KeyNotice) async throws {
        let service = InMemoryVaultService(password: password)
        let model = try await unlockedModel(service)
        await show(nil, service, in: model)
        #expect(model.sync.keyNotice == nil)
        let settings = {
            height(KeySettingsScreen(model: model) { KeySettingsActions(keys: model.keys, sync: model.sync) })
        }
        let settingsBefore = settings()
        await show(notice, service, in: model)
        #expect(model.sync.keyNotice != nil)
        #expect(settings() > settingsBefore + 40)

        await show(nil, service, in: model)
        model.keys.startRecoveryKeyRequest()
        guard case .recoveryKeyRequest(let form) = model.keys.screen else { throw WrongScreen() }
        form.password = password
        await form.submit()
        guard case .recoveryKey = model.keys.screen else { throw WrongScreen() }
        let keyBefore = settings()
        await show(notice, service, in: model)
        #expect(settings() > keyBefore + 40)
        // The key stays on the screen after a lock, and so does what is said about it.
        await model.lock()
        #expect(settings() > keyBefore + 40)
    }

    @Test func noticesAreDifferentAndOthersNeedNothingHere() {
        let texts = [SyncState.KeyNotice.unconfirmed, .refused].compactMap { $0.message.map { String(localized: $0) } }
        #expect(Set(texts).count == 2)
        #expect(texts.first?.contains("Keep the old password and recovery key") == true)
        for notice in [SyncState.KeyNotice.changedElsewhere, .damagedInCloud, .newerVersion] {
            #expect(notice.message == nil)
        }
    }
}
#endif
