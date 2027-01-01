import SealedSealCore
import SwiftUI

/// What the bar at the bottom of a narrow window offers, and what is left for its menu More.
struct ActionBar: Equatable {
    enum Item: Hashable {
        case importItems, newFolder, sort, layout
        case share, move, keep, moveToTrash
        case restore, deletePermanently, emptyTrash
        case more
    }

    /// The menu More. Nothing in it is also in the bar.
    struct More: Equatable {
        /// Very large text has no room for the button in the header.
        var hasSearch = false
        /// The actions on the selected items.
        var itemActions: Set<ItemAction> = []
        var hasTrash = false
        var hasSettings = false

        var isEmpty: Bool { self == More() }
    }

    let items: [Item]
    let disabled: Set<Item>
    let more: More

    func isEnabled(_ item: Item) -> Bool { !disabled.contains(item) }
}

extension ActionBar {
    /// - Parameter isHeaderTight: The header has no room for the search.
    @MainActor init(
        for model: VaultBrowser, canShareOut: Bool, hasSettings: Bool, isHeaderTight: Bool, isTouch: Bool = true
    ) {
        let isInTrash = model.location == .trash
        let selected = model.selectedItems
        let itemActions = model.itemActions(
            for: selected, canShareOut: canShareOut, isInTrash: isInTrash, isTouch: isTouch)
        var disabled: Set<Item> = []
        if model.isSelecting {
            if isInTrash {
                items = [.restore, .deletePermanently]
            } else {
                var items: [Item] = [.share, .move, .keep, .moveToTrash, .more]
                if !canShareOut { items.removeAll { $0 == .share } }
                // Without the sync there is nothing to choose, as in the menus of items.
                if !model.isSynchronized { items.removeAll { $0 == .keep } }
                self.items = items
            }
            more = More(itemActions: itemActions.subtracting(items.compactMap(\.itemAction)))
            if selected.isEmpty { disabled.formUnion(items) }
            if !ShareOut.canShare(selected) { disabled.insert(.share) }
            if !itemActions.contains(.chooseMode) { disabled.insert(.keep) }
        } else {
            // The trash has its own order.
            items = isInTrash ? [.emptyTrash, .layout, .more] : [.importItems, .newFolder, .sort, .layout, .more]
            more = More(
                hasSearch: isHeaderTight && model.canSearch && !model.search.isOpen, itemActions: itemActions,
                hasTrash: !isInTrash, hasSettings: hasSettings)
            if !model.showsFolder { disabled = [.importItems, .newFolder] }
            if !model.canEmptyTrash { disabled.insert(.emptyTrash) }
        }
        if more.isEmpty { disabled.insert(.more) }
        self.disabled = disabled.intersection(items)
    }
}

extension ActionBar.Item {
    /// The same action in `ItemMenu`.
    fileprivate var itemAction: ItemAction? {
        switch self {
        case .share: .share
        case .move: .move
        case .keep: .chooseMode
        case .moveToTrash: .moveToTrash
        case .restore: .restore
        case .deletePermanently: .deletePermanently
        case .importItems, .newFolder, .sort, .layout, .emptyTrash, .more: nil
        }
    }

    /// - Parameter layout: The one that is shown now; the bar offers the other one.
    func title(in layout: MainWindowView.ItemLayout) -> LocalizedStringResource {
        switch self {
        case .importItems: .mainWindow("Import")
        case .newFolder: .mainWindow("New Folder")
        case .sort: .mainWindow("Sort")
        case .layout: layout.other.title
        case .share: .mainWindow("Share")
        case .move: .mainWindow("Move")
        case .keep: .mainWindow("On Device")
        case .moveToTrash: .mainWindow("Trash (action)")
        case .restore: .mainWindow("Restore")
        case .deletePermanently: .mainWindow("Delete Permanently")
        case .emptyTrash: .mainWindow("Empty Trash")
        case .more: .mainWindow("More")
        }
    }

    func icon(in layout: MainWindowView.ItemLayout) -> String {
        switch self {
        case .importItems: "plus"
        case .newFolder: "folder.badge.plus"
        case .sort: "arrow.up.arrow.down"
        case .layout: layout.other.icon
        case .share: "square.and.arrow.up"
        case .move: "folder"
        case .keep: "arrow.down.circle"
        case .moveToTrash: "trash"
        case .restore: "arrow.uturn.backward"
        case .deletePermanently: "xmark.bin"
        case .emptyTrash: "trash"
        case .more: "ellipsis"
        }
    }
}

extension MainWindowView.ItemLayout {
    var other: Self { self == .list ? .grid : .list }

    fileprivate var title: LocalizedStringResource {
        switch self {
        case .list: .mainWindow("List")
        case .grid: .mainWindow("Grid")
        }
    }

    fileprivate var icon: String { self == .list ? "list.bullet" : "square.grid.2x2" }
}

extension VaultBrowser {
    /// The keyboard takes the place of the bar while the user types what to search for.
    func showsActionBar(isKeyboardOpen: Bool) -> Bool { !(search.isOpen && isKeyboardOpen) }
}
