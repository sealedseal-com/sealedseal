import Foundation
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// The stored choice between the list and the grid. What the windows show is in `FolderNavigationTests`.
@MainActor struct ItemLayoutTests {
    private typealias Layout = MainWindowView.ItemLayout

    private func model(_ defaults: UserDefaults) -> AppModel {
        AppModel(
            service: InMemoryVaultService(), sharingSource: SharingStub(), clipboard: RecoveryKeyClipboard(),
            defaults: defaults)
    }

    @Test func choiceIsStored() {
        let defaults = MemoryDefaults()
        #expect(model(defaults).itemLayout == .list)
        for layout in [Layout.grid, .list] {
            model(defaults).itemLayout = layout
            #expect(model(defaults).itemLayout == layout)
        }
    }

    @Test func unknownValueIsList() {
        let defaults = MemoryDefaults()
        for unknown: Any in ["", "columns", "Grid", 5] {
            defaults.set(unknown, forKey: "itemLayout")
            #expect(model(defaults).itemLayout == .list)
        }
        defaults.set("grid" as Any?, forKey: "itemLayout")
        #expect(model(defaults).itemLayout == .grid)
    }
}
