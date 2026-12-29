import SealedSealInMemoryVault
import SealedSealUI
import SwiftUI

@main
struct SealedSealApp: App {
    // Until the adapter of the real storage exists, the vault is only in memory and the window says so.
    @State private var model = AppModel(service: InMemoryVaultService())

    var body: some Scene {
        Window("SealedSeal", id: "main") {
            RootView(model: model, showsMemoryOnlyNotice: true)
                .frame(minWidth: 860, minHeight: 720)
        }
        .defaultSize(width: 1280, height: 800)
    }
}
