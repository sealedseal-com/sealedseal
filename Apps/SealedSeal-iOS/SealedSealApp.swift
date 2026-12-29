import SealedSealUI
import SealedSealVault
import SwiftUI

@main
struct SealedSealApp: App {
    @State private var model: AppModel
    @State private var lockMonitor: PhoneLockMonitor

    init() {
        let model = AppModel(service: StoredVaultService())
        let lockMonitor = PhoneLockMonitor(model: model)
        // Before the first window, so that no change of its state is missed.
        lockMonitor.start()
        _model = State(initialValue: model)
        _lockMonitor = State(initialValue: lockMonitor)
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
        }
    }
}
