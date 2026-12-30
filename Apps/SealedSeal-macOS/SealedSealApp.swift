import SealedSealInMemoryVault
import SealedSealUI
import SwiftUI

@main
struct SealedSealApp: App {
    @State private var model: AppModel
    @State private var autoLock: AutoLock
    @State private var lockMonitor: MacLockMonitor

    init() {
        // Until the real storage can import and read files, the vault is only in memory and the window says so.
        let model = AppModel(service: InMemoryVaultService())
        let autoLock = AutoLock { model.beginLocking() }
        _model = State(initialValue: model)
        _autoLock = State(initialValue: autoLock)
        _lockMonitor = State(initialValue: MacLockMonitor(model: model, autoLock: autoLock))
    }

    var body: some Scene {
        Window("SealedSeal", id: "main") {
            RootView(model: model, showsMemoryOnlyNotice: true)
                .frame(minWidth: 860, minHeight: 720)
                .onAppear { lockMonitor.start() }
        }
        .defaultSize(width: 1280, height: 800)

        Settings {
            LockSettingsView(autoLock: autoLock)
        }
    }
}
