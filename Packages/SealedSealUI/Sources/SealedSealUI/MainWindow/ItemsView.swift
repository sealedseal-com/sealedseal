import SealedSealCore
import SwiftUI

/// The content of the open folder or of the trash, or why there is nothing to show.
struct ItemsView: View {
    let model: VaultBrowser
    let layout: MainWindowView.ItemLayout
    let onPrompt: (Prompt) -> Void

    static let tileWidth: CGFloat = 148
    private static let tileSpacing: CGFloat = 12
    @FocusState private var isFocused: Bool
    @State private var width: CGFloat = 0
    @Environment(\.isTouch) private var isTouch
    @Environment(\.isNarrow) private var isNarrow

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                isFocused = true
                // A tap next to an item must not lose many selected ones.
                if !model.isSelecting { model.clearSelection() }
            }
            .contextMenu {
                if model.showsFolder, !model.isSelecting {
                    Button(.mainWindow("New Folder…")) { onPrompt(.newFolder) }
                }
            }
            .focusable()
            .focused($isFocused)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat], action: handle)
            #if os(macOS)
        .onCommand(#selector(NSResponder.selectAll(_:))) { model.selectAll() }
            #endif
            .onAppear { isFocused = true }
            // Command-A then means the items and not the text in the search.
            .onChange(of: model.isSelecting) { if model.isSelecting, !isTouch { isFocused = true } }
            .task(id: StatusRequest(selection: model.selection, revision: model.revision)) {
                await model.loadSelectedStatuses()
            }
    }

    private struct StatusRequest: Equatable {
        let selection: Set<FileID>
        let revision: Int
    }

    private var shown: Shown { Shown(order: model.order, items: model.items, request: model.scrollRequest) }

    @ViewBuilder private var content: some View {
        if model.loadFailed, !model.isShowingResults {
            EmptyState(icon: "exclamationmark.triangle", title: .mainWindow("The content could not be loaded")) {
                Button(.common("Try Again")) { Task { await model.reload() } }.buttonStyle(.themeSecondary)
            }
        } else if !model.isLoaded, !model.isShowingResults {
            Color.clear
        } else if !model.items.isEmpty {
            ScrollViewReader { scroll in
                VStack(spacing: 0) {
                    if layout == .list, !isTouch { ListHeading(model: model) }
                    ScrollView { items.padding(.bottom, 16) }
                        .onScrollTargetVisibilityChange(idType: FileID.self) { model.visibleItems = Set($0) }
                }
                .padding(.top, 8)
                .padding(.horizontal, edge)
                .onChange(of: model.cursor) { _, cursor in
                    if let cursor { scroll.scrollTo(cursor) }
                }
                .onChange(of: shown, initial: true) { old, new in
                    if let request = new.request {
                        scroll.scrollTo(request.id, anchor: request.isAtTop ? .top : .center)
                        model.scrollRequest = nil
                    } else if old.order != new.order {
                        // What was on the screen may now be anywhere.
                        if let id = model.cursor ?? new.items.first?.id { scroll.scrollTo(id) }
                    } else if let id = model.itemToKeep(from: old.items, to: new.items) {
                        scroll.scrollTo(id, anchor: .top)
                    }
                }
            }
            // The results start at the top, whatever was scrolled in the folder.
            .id(model.isShowingResults)
        } else if model.isShowingResults {
            EmptyState(icon: "magnifyingglass", title: .mainWindow("Nothing found")) {}
        } else if model.location == .trash {
            EmptyState(icon: "trash", title: .mainWindow("The trash is empty")) {}
        } else {
            EmptyState(
                icon: "folder",
                title: model.folders.isEmpty ? .mainWindow("The vault is empty") : .mainWindow("This folder is empty")
            ) {
                if !isTouch {
                    Text(
                        .mainWindow(
                            "Drop files or folders here or choose Import. You can add photos, videos, PDF and text files."
                        )
                    )
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                }
            }
        }
    }

    /// The background of a selected row on iPhone and iPad reaches into the space at the edge.
    private var edge: CGFloat {
        guard isTouch, layout == .list else { return 16 }
        return (isNarrow ? Theme.Metrics.narrowEdge : 20) - ListMetrics.selectionReach
    }

    @ViewBuilder private var items: some View {
        switch layout {
        case .list:
            LazyVStack(spacing: 0) {
                ForEach(model.items, id: \.id) { entry in
                    ItemRow(model: model, entry: entry, isSelected: model.selection.contains(entry.id))
                        .modifier(interactions(for: entry))
                }
            }
            .scrollTargetLayout()
        case .grid:
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: Self.tileWidth), spacing: Self.tileSpacing)],
                spacing: Self.tileSpacing
            ) {
                ForEach(model.items, id: \.id) { entry in
                    ItemTile(model: model, entry: entry, isSelected: model.selection.contains(entry.id))
                        .modifier(interactions(for: entry))
                }
            }
            .scrollTargetLayout()
            .padding(.top, 8)
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
        }
    }

    private func interactions(for entry: CatalogEntry) -> ItemInteractions {
        ItemInteractions(model: model, entry: entry, onPrompt: onPrompt) { isFocused = true }
    }

    // MARK: Keyboard

    private var itemsPerRow: Int {
        layout == .list ? 1 : max(1, Int((width + Self.tileSpacing) / (Self.tileWidth + Self.tileSpacing)))
    }

    private func handle(_ press: KeyPress) -> KeyPress.Result {
        let hasCommand = press.modifiers.contains(.command)
        let extending = press.modifiers.contains(.shift)
        // The arrows would replace the selection and Return would open a file.
        if model.isSelecting, !hasCommand { return .ignored }
        switch press.key {
        case .upArrow where hasCommand:
            guard !model.isShowingResults, let folder = model.currentFolder else { return .ignored }
            Task { await model.go(to: .folder(folder.parent)) }
        case .downArrow where hasCommand, .return: openCursor()
        case .upArrow: model.moveSelection(by: -itemsPerRow, extending: extending)
        case .downArrow: model.moveSelection(by: itemsPerRow, extending: extending)
        case .leftArrow where layout == .grid: model.moveSelection(by: -1, extending: extending)
        case .rightArrow where layout == .grid: model.moveSelection(by: 1, extending: extending)
        // The delete key of a Mac sends U+007F, `KeyEquivalent.delete` is U+0008.
        case .delete where hasCommand, "\u{7F}" where hasCommand: removeSelection()
        default: return .ignored
        }
        return .handled
    }

    private func openCursor() {
        guard let id = model.cursor else { return }
        Task { await model.open(id) }
    }

    private func removeSelection() {
        let ids = model.selectedItems.map(\.id)
        guard !ids.isEmpty else { return }
        if model.location == .trash {
            onPrompt(.deletePermanently(ids))
        } else {
            Task { await model.moveToTrash(ids) }
        }
    }
}

private struct Shown: Equatable {
    let order: ItemOrder
    let items: [CatalogEntry]
    let request: ScrollRequest?
}

extension VaultBrowser {
    /// The item that should be the first on the screen again. `nil` when nothing has moved, and at the top, where new
    /// items should be seen. So a change above the items on the screen does not move them away.
    fileprivate func itemToKeep(from old: [CatalogEntry], to new: [CatalogEntry]) -> FileID? {
        guard let top = old.firstIndex(where: { visibleItems.contains($0.id) }), top > 0 else { return nil }
        let places = Dictionary(uniqueKeysWithValues: new.enumerated().map { ($1.id, $0) })
        guard let kept = old[top...].first(where: { visibleItems.contains($0.id) && places[$0.id] != nil }) else {
            return nil
        }
        return places[kept.id] == top ? nil : kept.id
    }
}

private struct EmptyState<Detail: View>: View {
    let icon: String
    let title: LocalizedStringResource
    @ViewBuilder let detail: Detail

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 32)).foregroundStyle(Theme.Colors.textSecondary)
                .accessibilityHidden(true)
            Text(title).font(Theme.Fonts.bodyEmphasized)
            detail
        }
    }
}

/// The columns of the list: name, type, size, status.
private struct Columns<Name: View, Kind: View, Size: View, Status: View>: View {
    @ViewBuilder let name: Name
    @ViewBuilder let kind: Kind
    @ViewBuilder let size: Size
    @ViewBuilder let status: Status

    var body: some View {
        HStack(spacing: 16) {
            name.frame(maxWidth: .infinity, alignment: .leading)
            kind.frame(width: 80, alignment: .leading)
            size.frame(width: 96, alignment: .trailing)
            // The longest status does not fit on one line in Czech.
            status.lineLimit(2).frame(width: 220, alignment: .leading)
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
    }
}

private struct ListHeading: View {
    let model: VaultBrowser

    var body: some View {
        Columns {
            SortHeading(model: model, criterion: .name)
        } kind: {
            SortHeading(model: model, criterion: .type)
        } size: {
            SortHeading(model: model, criterion: .size)
        } status: {
            Text(.mainWindow("Status")).accessibilityHidden(true)
        }
        .font(Theme.Fonts.sectionHeading)
        .tracking(Theme.Fonts.sectionHeadingTracking)
        .textCase(.uppercase)
        .foregroundStyle(Theme.Colors.textSecondary)
        .padding(.vertical, 10)
    }
}

/// The distances of the list, all in one place. The size of the pictures is `ItemPicture.rowSide`.
enum ListMetrics {
    /// Above and below the content of a row on iPhone and iPad. With the picture the row has at least 44 points.
    static let touchPadding: CGFloat = 8
    /// How far the background of a selected row reaches beyond the content on each side on iPhone and iPad.
    static let selectionReach: CGFloat = 8
    /// Between the name and the details under it on iPhone and iPad.
    static let lineSpacing: CGFloat = 1
    /// The height of a row with columns on the Mac. A status on two lines fits in it.
    static let columnsHeight: CGFloat = 40
}

struct ItemRow: View {
    let model: VaultBrowser
    let entry: CatalogEntry
    let isSelected: Bool
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        Group {
            if isTouch { lines } else { columns.frame(height: ListMetrics.columnsHeight) }
        }
        .background(isSelected ? Theme.Colors.rowSelection : .clear, in: RoundedRectangle(cornerRadius: 8))
    }

    /// The columns of the Mac do not fit iPhone, and with large text not even iPad.
    private var lines: some View {
        ItemLines {
            if model.isSelecting {
                // Not larger than the picture, so that very large text keeps its space.
                SelectionMark(isSelected: isSelected).symbolAtEdge(margin: 2, relativeTo: .title2)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            }
        } picture: {
            picture
        } name: {
            title.lineLimit(2)
            ResultPlace(model: model, entry: entry)
        } details: {
            Group {
                ItemSize(model: model, entry: entry)
                ItemStatusLabel(model: model, id: entry.id)
            }
            .font(Theme.Fonts.caption)
        }
    }

    private var picture: some View { ItemPicture(model: model, entry: entry, size: .row) }

    private var title: some View {
        Text(verbatim: entry.name).truncationMode(.middle)
            .font(isSelected ? Theme.Fonts.bodyEmphasized : Theme.Fonts.body)
    }

    private var columns: some View {
        Columns {
            HStack(spacing: 10) {
                if model.isSelecting { SelectionMark(isSelected: isSelected) }
                picture
                VStack(alignment: .leading, spacing: 0) {
                    title
                    ResultPlace(model: model, entry: entry)
                }
            }
        } kind: {
            Text(entry.typeTitle).foregroundStyle(Theme.Colors.textSecondary)
        } size: {
            ItemSize(model: model, entry: entry)
        } status: {
            ItemStatusLabel(model: model, id: entry.id)
        }
    }
}

/// A row without columns: the mark and the picture are centered against the name and the details under it.
struct ItemLines<Mark: View, Picture: View, Name: View, Details: View>: View {
    @ViewBuilder let mark: Mark
    @ViewBuilder let picture: Picture
    @ViewBuilder let name: Name
    @ViewBuilder let details: Details
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 12) {
            mark
            HStack(spacing: 10) {
                picture
                VStack(alignment: .leading, spacing: ListMetrics.lineSpacing) {
                    name
                    // One layout of the same views, because the label would lose its status in a new one.
                    detailsLayout { details }
                }
            }
        }
        .padding(.vertical, ListMetrics.touchPadding)
        .padding(.horizontal, ListMetrics.selectionReach)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var detailsLayout: AnyLayout {
        typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: ListMetrics.lineSpacing))
            : AnyLayout(HStackLayout(spacing: 12))
    }
}

struct ItemTile: View {
    static let padding: CGFloat = 12
    /// Less than of the rest, because the status is the longest text.
    static let statusPadding: CGFloat = 3

    let model: VaultBrowser
    let entry: CatalogEntry
    let isSelected: Bool

    var body: some View {
        VStack(spacing: 6) {
            ItemPicture(model: model, entry: entry, size: .tile)
            Text(verbatim: entry.name).lineLimit(1).truncationMode(.middle)
                .font(isSelected ? Theme.Fonts.bodyEmphasized : Theme.Fonts.body)
            ResultPlace(model: model, entry: entry)
            ItemSize(model: model, entry: entry).font(Theme.Fonts.caption)
            ItemStatusLabel(model: model, id: entry.id).font(Theme.Fonts.caption).lineLimit(1)
                .padding(.horizontal, Self.statusPadding - Self.padding)
        }
        .padding(Self.padding)
        .frame(maxWidth: .infinity)
        .background(
            isSelected ? Theme.Colors.rowSelection : .clear,
            in: RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius)
                .strokeBorder(isSelected ? Theme.Colors.controlBorder : Theme.Colors.rowSeparator)
        )
        .overlay(alignment: .topTrailing) {
            if model.isSelecting {
                // The picture under it may have any color.
                SelectionMark(isSelected: isSelected).background(Theme.Colors.background, in: Circle()).padding(8)
            }
        }
    }
}

/// The size of a file or the number of items in a folder. Nothing for a folder in the trash.
private struct ItemSize: View {
    let model: VaultBrowser
    let entry: CatalogEntry

    var body: some View {
        Group {
            if let layout = entry.layout {
                Text(layout.plaintextLength, format: .vaultSize)
            } else if let folder = model.folder(entry.id) {
                Text(.mainWindow("\(folder.itemCount) items"))
            } else {
                Text(verbatim: " ")
            }
        }
        .foregroundStyle(Theme.Colors.textSecondary)
    }
}

extension CatalogEntry {
    var typeTitle: LocalizedStringResource {
        switch kind {
        case .folder: .mainWindow("Folder")
        case .photo: .mainWindow("Photo")
        case .video: .mainWindow("Video")
        case .pdf: .mainWindow("PDF")
        case .text: .mainWindow("Text")
        case .other: FileSort(forFilename: name).title
        }
    }
}

extension FormatStyle where Self == ByteCountFormatStyle {
    static var vaultSize: ByteCountFormatStyle { .byteCount(style: .file, spellsOutZero: false) }
}
