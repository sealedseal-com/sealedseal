import SealedSealCore
import SwiftUI
import UniformTypeIdentifiers

/// What can be done with items.
enum ItemAction: Hashable {
    case open, showInFolder, rename, choosePicture, removePicture, export, share, move, uploadOverCellular
    /// The mode of the content, or removing it from the device.
    case chooseMode
    case moveToTrash, restore, deletePermanently
}

extension VaultBrowser {
    /// Everything the menu of the items offers. Sharing also when it is disabled, see `ItemMenu`.
    /// - Parameter isInTrash: Whether the items are there. The sidebar has folders of the vault also while it is open.
    func itemActions(
        for entries: [CatalogEntry], canShareOut: Bool, isInTrash: Bool, isTouch: Bool
    ) -> Set<ItemAction> {
        guard let first = entries.first else { return [] }
        if isInTrash { return [.restore, .deletePermanently] }
        var actions: Set<ItemAction> = [.move, .moveToTrash]
        if entries.count == 1 { actions.insert(.rename) }
        if entries.count == 1, first.kind == .folder {
            actions.insert(.choosePicture)
            if foldersWithPicture.contains(first.id) { actions.insert(.removePicture) }
        }
        // By touch selecting leaves out what goes elsewhere.
        if entries.count == 1, !isSelecting || !isTouch {
            if canOpen(first) { actions.insert(.open) }
            if isShowingResults { actions.insert(.showInFolder) }
            if first.kind != .folder, !isTouch { actions.insert(.export) }
        }
        // While selecting, the actions stay at their places.
        if canShareOut, isSelecting || ShareOut.canShare(entries) { actions.insert(.share) }
        if !waitingForWiFi(entries).isEmpty { actions.insert(.uploadOverCellular) }
        if modeChoice(for: entries) != nil { actions.insert(.chooseMode) }
        return actions
    }
}

/// The actions on items, in context menus, in the header, in the bar at the bottom and in the row on the Mac.
struct ItemMenu: View {
    let model: VaultBrowser
    let entries: [CatalogEntry]
    let isInTrash: Bool
    let onPrompt: (Prompt) -> Void
    /// What the share sheet points to.
    var anchor: ShareAnchor?
    /// Starts selecting by touch; `nil` where there is nothing to select or it already runs.
    var onSelect: (() -> Void)?
    /// Leaves out the other actions, because they have their own buttons; `nil` shows all.
    var only: Set<ItemAction>?
    @Environment(\.isTouch) private var isTouch
    @Environment(ShareOut.self) private var shareOut: ShareOut?

    private var ids: [FileID] { entries.map(\.id) }

    var body: some View {
        let all = model.itemActions(for: entries, canShareOut: shareOut != nil, isInTrash: isInTrash, isTouch: isTouch)
        let actions = only.map(all.intersection) ?? all
        if let onSelect {
            Button(.mainWindow("Select"), systemImage: "checkmark.circle", action: onSelect)
            Divider()
        }
        if isInTrash {
            if actions.contains(.restore) {
                Button(.mainWindow("Restore")) { Task { await model.restore(ids) } }
            }
            if actions.contains(.deletePermanently) {
                Button(.mainWindow("Delete Permanently…"), role: .destructive) { onPrompt(.deletePermanently(ids)) }
            }
        } else {
            if let entry = entries.first { single(entry, actions) }
            if let shareOut, actions.contains(.share) {
                Button(.mainWindow("Share…")) { shareOut.ask(entries, from: anchor) }
                    .disabled(!ShareOut.canShare(entries))
            }
            if actions.contains(.move) { Button(.mainWindow("Move to…")) { onPrompt(.move(ids)) } }
            if actions.contains(.uploadOverCellular) {
                Divider()
                Button(.mainWindow("Upload Over Cellular")) {
                    Task { await model.uploadOverCellular(model.waitingForWiFi(entries)) }
                }
            }
            if actions.contains(.chooseMode) {
                Divider()
                ItemModeChoice(model: model, entries: entries)
            }
            if actions.contains(.moveToTrash) {
                Divider()
                Button(.mainWindow("Move to Trash"), role: .destructive) { Task { await model.moveToTrash(ids) } }
            }
        }
    }

    /// The actions on one item only.
    @ViewBuilder private func single(_ entry: CatalogEntry, _ actions: Set<ItemAction>) -> some View {
        if actions.contains(.open) {
            Button(.mainWindow("Open")) { Task { await model.open(entry.id) } }
        }
        if actions.contains(.showInFolder) {
            Button(.mainWindow("Show in Folder")) { Task { await model.showInFolder(entry.id) } }
        }
        if actions.contains(.rename) { Button(.mainWindow("Rename…")) { onPrompt(.rename(entry)) } }
        if actions.contains(.choosePicture) {
            Button(.mainWindow("Choose Picture…")) { onPrompt(.choosePicture(entry)) }
                .disabled(!model.foldersWithPictureSources.contains(entry.id))
        }
        if actions.contains(.removePicture) {
            Button(.mainWindow("Remove Picture")) { Task { await model.setPicture(of: entry.id, from: nil) } }
        }
        if actions.contains(.export) {
            Button(.mainWindow("Export…")) { onPrompt(.export(entry)) }.disabled(model.isExporting)
        }
    }
}

/// Where the content of the items is kept, as items of a menu.
struct ItemModeChoice: View {
    let model: VaultBrowser
    let entries: [CatalogEntry]

    var body: some View {
        if let choice = model.modeChoice(for: entries) {
            let ids = entries.map(\.id)
            ModeChoiceItems(choice: choice) { mode in
                Task { await model.setMode(mode, of: ids) }
            } onRemove: {
                Task { await model.removeFromDevice(ids) }
            }
        }
    }
}

/// Selecting, opening, the menu, dragging and VoiceOver, the same for a row and a tile.
struct ItemInteractions: ViewModifier {
    let model: VaultBrowser
    let entry: CatalogEntry
    let onPrompt: (Prompt) -> Void
    let onClick: () -> Void
    @Environment(\.isTouch) private var isTouch
    @State private var anchor = ShareAnchor()

    /// The whole selection when the item is part of it, otherwise only the item.
    private var targets: [CatalogEntry] {
        model.selection.contains(entry.id) ? model.selectedItems : [entry]
    }

    func body(content: Content) -> some View {
        let isInTrash = model.location == .trash
        let item =
            content
            .contentShape(Rectangle())
            #if os(macOS)
        .overlay {
            ItemMouse(folder: entry.kind == .folder && !isInTrash ? entry.id : nil) { click in
                onClick()
                let mode = Self.selectionMode(of: click.modifierFlags)
                if model.selectByClick(entry.id, mode, count: click.clickCount) { open() }
            } onDrag: {
                model.startDrag(of: targets)
            }
        }
        // The right button, which `ItemMouse` leaves to the menu, is a tap too. Without this one the gesture around the
        // items would clear the selection, and the open menu would change to the one for this item only.
        .onTapGesture(perform: onClick)
            #else
        .onTapGesture {
            onClick()
            tap()
        }
            #endif
            .contextMenu {
                #if os(macOS)
                // Nothing else tells that the menu is not for the selected items.
                if !model.selection.isEmpty, !model.selection.contains(entry.id) {
                    Section { Text(verbatim: entry.name) }
                }
                #endif
                ItemMenu(
                    model: model, entries: targets, isInTrash: isInTrash, onPrompt: onPrompt, anchor: anchor,
                    onSelect: isTouch && !model.isSelecting ? { model.startSelecting(with: entry.id) } : nil)
            }
            .shareAnchor(anchor)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(model.selection.contains(entry.id) ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction {
                if isTouch { tap() } else { _ = model.selectByClick(entry.id, .replace, count: 1) }
            }
            .accessibilityAction(named: Text(.mainWindow("Open"))) { open() }
        if isInTrash {
            item
        } else if entry.kind == .folder {
            draggable(item).dropsIntoFolder(entry.id, of: model, isHighlighted: isUnderDrop)
        } else {
            draggable(item)
        }
    }

    /// The default image of a drag would be a copy of the item with its name and thumbnail.
    private func draggable(_ item: some View) -> some View {
        #if os(macOS)
        // `ItemMouse` drags.
        item
        #else
        item.onDrag {
            VaultItemsDrag.provider(for: targets.map(\.id))
        } preview: {
            DragPicture(entries: targets)
        }
        #endif
    }

    private var isUnderDrop: Bool {
        #if os(macOS)
        model.folderUnderDrop == entry.id
        #else
        false
        #endif
    }

    private func tap() {
        if !model.selectByTap(entry.id) { open() }
    }

    private func open() {
        Task { await model.open(entry.id) }
    }

    #if os(macOS)
    private static func selectionMode(of flags: NSEvent.ModifierFlags) -> VaultBrowser.SelectionMode {
        flags.contains(.shift) ? .extend : flags.contains(.command) ? .toggle : .replace
    }
    #endif
}

/// Items dragged within the window on iPhone and iPad; the Mac has `ItemsDrag`. The data holds only their random
/// identifiers, never names or content.
enum VaultItemsDrag {
    /// Declared in the `Info.plist` of the app.
    static let type = UTType(exportedAs: "com.sealedseal.vault-items", conformingTo: .data)

    static func provider(for ids: [FileID]) -> NSItemProvider {
        let provider = NSItemProvider()
        let data = try? JSONEncoder().encode(ids)
        provider.registerDataRepresentation(for: type, visibility: .ownProcess) { completion in
            completion(data, nil)
            return nil
        }
        return provider
    }

    @MainActor static func ids(from provider: NSItemProvider) async -> [FileID] {
        let data: Data? = await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(for: type) { data, _ in continuation.resume(returning: data) }
        }
        return data.flatMap { try? JSONDecoder().decode([FileID].self, from: $0) } ?? []
    }

    @MainActor static func fileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }
}

extension View {
    /// Files and folders from outside are imported into the folder, items of the vault are moved into it.
    /// - Parameter isHighlighted: Something else found that the drag is over it.
    func dropsIntoFolder(
        _ folder: FileID?, of model: VaultBrowser, isEnabled: Bool = true, isHighlighted: Bool = false
    ) -> some View {
        modifier(FolderDrop(model: model, folder: folder, isEnabled: isEnabled, isHighlighted: isHighlighted))
    }
}

struct DropHighlight: View {
    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Metrics.smallRadius)
            .strokeBorder(Theme.Colors.accent, lineWidth: 2)
            .allowsHitTesting(false)
    }
}

private struct FolderDrop: ViewModifier {
    let model: VaultBrowser
    let folder: FileID?
    let isEnabled: Bool
    let isHighlighted: Bool
    @Environment(\.isTouch) private var isTouch
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .overlay { if isHighlighted || isTargeted && isEnabled { DropHighlight() } }
            .onDrop(
                of: isTouch ? [VaultItemsDrag.type] : [VaultItemsDrag.type, .fileURL], isTargeted: $isTargeted,
                perform: { isEnabled && model.takeDrop($0, into: folder, isTouch: isTouch) })
    }
}

extension VaultBrowser {
    /// Returns whether there was anything to take.
    func takeDrop(_ providers: [NSItemProvider], into folder: FileID?, isTouch: Bool = false) -> Bool {
        #if os(macOS)
        // Own items are always moved, also when the system offers their promised files.
        if let ids = drag?.takeForMove() {
            // A folder dropped on itself stays where it is, with everything dragged with it.
            if let folder, ids.contains(folder) { return false }
            Task { await move(ids, into: folder) }
            return true
        }
        #endif
        let files = isTouch ? [] : providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        let items = providers.filter { $0.hasItemConformingToTypeIdentifier(VaultItemsDrag.type.identifier) }
        guard !files.isEmpty || !items.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            for provider in files {
                if let url = await VaultItemsDrag.fileURL(from: provider) { urls.append(url) }
            }
            var ids: [FileID] = []
            for provider in items { ids += await VaultItemsDrag.ids(from: provider) }
            await move(ids, into: folder)
            if urls.count < files.count { problem = .vault(.sourceUnreadable) }
            await importItems(urls, into: folder)
        }
        return true
    }
}
