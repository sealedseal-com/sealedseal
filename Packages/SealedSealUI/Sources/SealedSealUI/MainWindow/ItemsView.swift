import SealedSealCore
import SwiftUI

/// The content of the open folder or of the trash, or why there is nothing to show.
struct ItemsView: View {
    let model: VaultBrowser
    let layout: MainWindowView.ItemLayout
    let onPrompt: (Prompt) -> Void

    private static let tileWidth: CGFloat = 148
    private static let tileSpacing: CGFloat = 12
    @FocusState private var isFocused: Bool
    @State private var width: CGFloat = 0
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .onTapGesture {
                isFocused = true
                model.clearSelection()
            }
            .contextMenu {
                if model.location != .trash { Button(.mainWindow("New Folder…")) { onPrompt(.newFolder) } }
            }
            .focusable()
            .focused($isFocused)
            .focusEffectDisabled()
            .onKeyPress(phases: [.down, .repeat], action: handle)
            #if os(macOS)
        .onCommand(#selector(NSResponder.selectAll(_:))) { model.selectAll() }
            #endif
            .onAppear { isFocused = true }
    }

    @ViewBuilder private var content: some View {
        if model.loadFailed {
            EmptyState(icon: "exclamationmark.triangle", title: .mainWindow("The content could not be loaded")) {
                Button(.common("Try Again")) { Task { await model.reload() } }.buttonStyle(.themeSecondary)
            }
        } else if !model.isLoaded {
            Color.clear
        } else if !model.items.isEmpty {
            ScrollViewReader { scroll in
                VStack(spacing: 0) {
                    if layout == .list, !isTouch { ListHeading() }
                    ScrollView { items.padding(.bottom, 16) }
                }
                .padding(EdgeInsets(top: 8, leading: 16, bottom: 0, trailing: 16))
                .onChange(of: model.cursor) { _, cursor in
                    if let cursor { scroll.scrollTo(cursor) }
                }
            }
        } else if model.location == .trash {
            EmptyState(icon: "trash", title: .mainWindow("The trash is empty")) {}
        } else {
            EmptyState(
                icon: "folder",
                title: model.folders.isEmpty ? .mainWindow("The vault is empty") : .mainWindow("This folder is empty")
            ) {
                if !isTouch {
                    Text(
                        .mainWindow("Drop files here or choose Import. You can add photos, videos, PDF and text files.")
                    )
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                }
            }
        }
    }

    @ViewBuilder private var items: some View {
        switch layout {
        case .list:
            LazyVStack(spacing: 0) {
                ForEach(model.items, id: \.id) { entry in
                    ItemRow(model: model, entry: entry, isSelected: model.selection.contains(entry.id))
                        .modifier(interactions(for: entry))
                }
                Theme.Colors.rowSeparator.frame(height: 1)
            }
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
        switch press.key {
        case .upArrow where hasCommand:
            guard let folder = model.currentFolder else { return .ignored }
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
            status.frame(width: 220, alignment: .leading)
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
    }
}

private struct ListHeading: View {
    var body: some View {
        Columns {
            Text(.mainWindow("Name"))
        } kind: {
            Text(.mainWindow("Type"))
        } size: {
            Text(.mainWindow("Size"))
        } status: {
            Text(.mainWindow("Status"))
        }
        .font(Theme.Fonts.sectionHeading)
        .tracking(Theme.Fonts.sectionHeadingTracking)
        .textCase(.uppercase)
        .foregroundStyle(Theme.Colors.textSecondary)
        .padding(.vertical, 10)
        .accessibilityHidden(true)
    }
}

private struct ItemRow: View {
    let model: VaultBrowser
    let entry: CatalogEntry
    let isSelected: Bool
    @Environment(\.isTouch) private var isTouch
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if isTouch { lines } else { columns.frame(height: 45) }
        }
        .background(isSelected ? Theme.Colors.rowSelection : .clear, in: RoundedRectangle(cornerRadius: 8))
        .overlay(alignment: .top) { Theme.Colors.rowSeparator.frame(height: 1) }
    }

    /// The columns of the Mac do not fit iPhone, and with large text not even iPad.
    private var lines: some View {
        VStack(alignment: .leading, spacing: 4) {
            name.lineLimit(2)
            // One layout of the same views, because the label would lose its status in a new one.
            detailsLayout {
                ItemSize(model: model, entry: entry)
                ItemStatusLabel(model: model, id: entry.id)
            }
            .font(Theme.Fonts.caption)
            .padding(.leading, 28)
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var detailsLayout: AnyLayout {
        typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 12))
    }

    private var name: some View {
        HStack(spacing: 10) {
            Image(systemName: entry.kind.icon).font(.system(size: 15))
                .foregroundStyle(Theme.Colors.textSecondary)
                .frame(width: 18)
                .accessibilityHidden(true)
            Text(verbatim: entry.name).truncationMode(.middle)
                .font(isSelected ? Theme.Fonts.bodyEmphasized : Theme.Fonts.body)
        }
    }

    private var columns: some View {
        Columns {
            name
        } kind: {
            Text(entry.kind.title).foregroundStyle(Theme.Colors.textSecondary)
        } size: {
            ItemSize(model: model, entry: entry)
        } status: {
            ItemStatusLabel(model: model, id: entry.id)
        }
    }
}

private struct ItemTile: View {
    let model: VaultBrowser
    let entry: CatalogEntry
    let isSelected: Bool

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: entry.kind.icon).font(.system(size: 34, weight: .light))
                .foregroundStyle(Theme.Colors.textSecondary)
                .frame(height: 64)
                .accessibilityHidden(true)
            Text(verbatim: entry.name).lineLimit(1).truncationMode(.middle)
                .font(isSelected ? Theme.Fonts.bodyEmphasized : Theme.Fonts.body)
            ItemSize(model: model, entry: entry).font(Theme.Fonts.caption)
            ItemStatusLabel(model: model, id: entry.id).font(Theme.Fonts.caption).lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(
            isSelected ? Theme.Colors.rowSelection : .clear,
            in: RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius)
                .strokeBorder(isSelected ? Theme.Colors.controlBorder : Theme.Colors.rowSeparator))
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

private struct ItemStatusLabel: View {
    let model: VaultBrowser
    let id: FileID
    @State private var state: ItemState?

    var body: some View {
        Group {
            switch state {
            // The states of the sync get their own texts together with the switch.
            case .onDevice, .onlyOnThisDevice, .waitingForUpload, .uploading:
                label(.mainWindow("On device"), icon: "checkmark.circle")
            case .partial, .downloading: label(.mainWindow("Partly on device"), icon: "circle.dotted")
            case .inCloudOnly, .notUploadedYet: label(.mainWindow("Not on device"), icon: "circle.dotted")
            case .missing:
                label(.mainWindow("Content is missing"), icon: "exclamationmark.triangle", color: Theme.Colors.error)
            case nil: Text(verbatim: " ")
            }
        }
        .task(id: model.revision) { state = await model.status(of: id)?.state }
    }

    private func label(
        _ text: LocalizedStringResource, icon: String, color: Color = Theme.Colors.textSecondary
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).frame(width: 16).accessibilityHidden(true)
            Text(text)
        }
        .foregroundStyle(color)
    }
}

extension EntryKind {
    var icon: String {
        switch self {
        case .folder: "folder"
        case .photo: "photo"
        case .video: "play.rectangle"
        case .pdf, .text: "doc"
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .folder: .mainWindow("Folder")
        case .photo: .mainWindow("Photo")
        case .video: .mainWindow("Video")
        case .pdf: .mainWindow("PDF")
        case .text: .mainWindow("Text")
        }
    }
}

extension FormatStyle where Self == ByteCountFormatStyle {
    static var vaultSize: ByteCountFormatStyle { .byteCount(style: .file, spellsOutZero: false) }
}
