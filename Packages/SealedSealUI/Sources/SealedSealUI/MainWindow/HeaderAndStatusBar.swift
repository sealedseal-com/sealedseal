import SwiftUI

/// The path, the search, the list/grid switch and Import. On iPad also the actions on the selection; the Mac has them in
/// `ActionRowView`.
struct HeaderView: View {
    /// The empty space on the left and on the right.
    static let edge: CGFloat = 28

    let model: VaultBrowser
    @Binding var layout: MainWindowView.ItemLayout
    let onPrompt: (Prompt) -> Void
    let onImport: (ImportChoice) -> Void
    @Environment(\.isTouch) private var isTouch
    @State private var anchor = ShareAnchor()
    @State private var width = CGFloat.infinity

    /// The names of the switch would leave too little for the title and the search.
    private var isTight: Bool { width < (isTouch ? 680 : 800) }
    /// iPad upright and smaller windows: the path is the only way to the folders in between, so it needs some room.
    private var hasImportIcon: Bool { isTouch && width < 600 }
    private var hasNewFolderInMenu: Bool { isTouch && width < 500 }

    var body: some View {
        HStack(spacing: hasNewFolderInMenu ? 8 : 12) {
            if isTouch, model.search.isOpen {
                VaultSearchField(model: model).frame(maxWidth: .infinity, minHeight: 50)
                CancelSearchButton(model: model).fixedSize()
            } else {
                HeaderTitle(model: model)
                if isTouch {
                    if model.canSearch { SearchButton(model: model) }
                } else if model.canSearch {
                    VaultSearchField(model: model).frame(minWidth: 110, maxWidth: 220)
                }
            }
            if isTouch {
                let selected = model.selectedItems
                Menu {
                    StartSelectingButton(model: model)
                    if !selected.isEmpty {
                        ItemMenu(
                            model: model, entries: selected, isInTrash: model.location == .trash, onPrompt: onPrompt,
                            anchor: anchor)
                        if model.location != .trash { Divider() }
                    }
                    if hasNewFolderInMenu, model.location != .trash {
                        Button(.mainWindow("New Folder"), systemImage: "folder.badge.plus") { onPrompt(.newFolder) }
                            .disabled(!model.showsFolder)
                    }
                    SortMenu(model: model)
                } label: {
                    HeaderIcon(name: "ellipsis")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.themeSecondary)
                .fixedSize()
                .shareAnchor(anchor)
                .accessibilityLabel(Text(.mainWindow("Actions")))
                .background {
                    // A command in a closed menu may not get its keys.
                    if hasNewFolderInMenu, model.location != .trash {
                        Button("") { onPrompt(.newFolder) }.keyboardShortcut("n", modifiers: [.command, .shift])
                            .disabled(!model.showsFolder).opacity(0).accessibilityHidden(true)
                    }
                }
                .help(Text(.mainWindow("Actions")))
            }
            if model.location == .trash {
                if isTouch {
                    EmptyTrashButton(model: model, onPrompt: onPrompt).buttonStyle(.themeSecondary).fixedSize()
                }
            } else if !hasNewFolderInMenu {
                Button {
                    onPrompt(.newFolder)
                } label: {
                    HeaderIcon(name: "folder.badge.plus")
                }
                .buttonStyle(.themeSecondary)
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .accessibilityLabel(Text(.mainWindow("New Folder")))
                .help(Text(.mainWindow("New Folder")))
                .disabled(!model.showsFolder)
            }
            HStack(spacing: 0) {
                switchPart(.list, title: .mainWindow("List"), icon: "list.bullet")
                switchPart(.grid, title: .mainWindow("Grid"), icon: "square.grid.2x2")
            }
            .padding(3)
            .background(Theme.Colors.control, in: RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(.mainWindow("View")))
            if model.location != .trash {
                if isTouch {
                    Menu {
                        ImportButtons(onImport: onImport)
                    } label: {
                        importLabel
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(.themePrimary)
                    .fixedSize()
                    .disabled(!model.showsFolder)
                } else {
                    Button {
                        onImport(.files)
                    } label: {
                        importLabel
                    }
                    .buttonStyle(.themePrimary)
                    .keyboardShortcut("i")
                    .disabled(!model.showsFolder)
                }
            }
        }
        .padding(.horizontal, Self.edge)
        .padding(.vertical, 16)
        // The width there is, also when the content needs more.
        .frame(minWidth: 0, maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
    }

    @ViewBuilder private var importLabel: some View {
        if hasImportIcon {
            HeaderIcon(name: "plus").accessibilityLabel(Text(.mainWindow("Import")))
        } else {
            Label {
                Text(.mainWindow("Import"))
            } icon: {
                Image(systemName: "plus")
            }
        }
    }

    private func switchPart(
        _ part: MainWindowView.ItemLayout, title: LocalizedStringResource, icon: String
    ) -> some View {
        let isSelected = layout == part
        let shape = RoundedRectangle(cornerRadius: Theme.Metrics.smallRadius)
        return Button {
            layout = part
        } label: {
            Group {
                if isTight { HeaderIcon(name: icon) } else { Text(title).fixedSize() }
            }
            .foregroundStyle(isSelected ? Theme.Colors.textPrimary : Theme.Colors.textSecondary)
            .padding(.horizontal, 14)
            .frame(minHeight: Theme.Metrics.controlHeight)
            .background(isSelected ? Theme.Colors.controlBorder : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .help(Text(title))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// What the user is going to pick. On iPhone and iPad the system offers photos, files and folders separately. The panel of
/// the Mac takes them together, so the choice means nothing there.
enum ImportChoice {
    case photos, files, folder
}

struct ImportButtons: View {
    let onImport: (ImportChoice) -> Void

    var body: some View {
        Button(.mainWindow("Photos…"), systemImage: "photo.on.rectangle") { onImport(.photos) }
        Button(.mainWindow("Files…"), systemImage: "doc") { onImport(.files) }
        Button(.mainWindow("Folder…"), systemImage: "folder") { onImport(.folder) }
    }
}

extension VaultBrowser {
    /// The name of what is open.
    var title: Text { title(of: location) }

    func title(of location: VaultLocation) -> Text {
        switch location {
        case .trash: Text(.mainWindow("Trash"))
        case .folder(let id):
            id.flatMap(folder).map { Text(verbatim: $0.entry.name) } ?? Text(.mainWindow("Vault"))
        }
    }
}

extension VaultBrowser {
    /// The number of items, on the Mac also of the selected ones. iPhone and iPad have it in the header.
    func countTitle(isTouch: Bool) -> LocalizedStringResource {
        isTouch || (selection.isEmpty && !isSelecting)
            ? .mainWindow("\(items.count) items") : .mainWindow("\(selection.count) of \(items.count) selected")
    }
}

struct HeaderIcon: View {
    let name: String

    var body: some View {
        Image(systemName: name).frame(width: 16)
    }
}

/// What the running import does and how far it is.
struct ImportStatus: View {
    let progress: ImportProgress

    var body: some View {
        HStack(spacing: 8) {
            if progress.isDownloading {
                Text(.mainWindow("Downloading the file…")).fixedSize()
            } else {
                let number = min(progress.finishedFiles + 1, progress.totalFiles)
                Text(.mainWindow("Importing \(number) of \(progress.totalFiles)")).fixedSize()
            }
            Text(verbatim: progress.fileName).lineLimit(1).truncationMode(.middle)
            if let part = progress.shown {
                ThinProgressBar(value: part, height: 3).frame(width: 120)
            } else {
                ProgressView().controlSize(.mini)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(
            progress.shown.map { Text($0, format: .percent.precision(.fractionLength(0))) } ?? Text(verbatim: ""))
    }
}

/// The number of items and the work in progress.
struct StatusBar: View {
    let model: VaultBrowser
    var onSettings: (() -> Void)?
    @Environment(AutoLock.self) private var autoLock: AutoLock?
    @Environment(SyncModel.self) private var sync: SyncModel?
    @Environment(\.isNarrow) private var isNarrow
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        let layout =
            isNarrow
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 20))
        layout {
            Text(model.countTitle(isTouch: isTouch)).opacity(model.isLoaded ? 1 : 0)
            if let progress = model.importProgress {
                ImportStatus(progress: progress)
                Button(.common("Cancel")) { model.cancelImport() }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.Colors.accent)
            }
            if let progress = model.emptyTrashProgress { EmptyTrashStatus(progress: progress) }
            if model.isExporting { Text(.mainWindow("Exporting…")) }
            // There is no room for both; the import ends soon.
            if let sync, model.importProgress == nil { SyncStatusLabel(sync: sync, onSettings: onSettings) }
            if !isNarrow { Spacer(minLength: 0) }
            if let autoLock {
                HStack(spacing: 6) {
                    Image(systemName: "lock").accessibilityHidden(true)
                        .symbolAtEdge(margin: isNarrow ? 2 : 0, relativeTo: .footnote)
                    Text(.mainWindow("Locks after \(autoLock.minutes) minutes of inactivity"))
                }
                .fixedSize()
            }
        }
        .font(Theme.Fonts.caption)
        .foregroundStyle(Theme.Colors.textSecondary)
        .padding(.horizontal, isNarrow ? Theme.Metrics.narrowEdge : 28)
        .padding(.vertical, isNarrow ? 10 : 0)
        .frame(maxWidth: .infinity, minHeight: 41, alignment: .leading)
    }
}
