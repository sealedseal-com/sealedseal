import SwiftUI

/// The top of a narrow window: the way back, the name of the open folder, everything else in one menu, and Lock.
struct NarrowHeaderView: View {
    let model: VaultBrowser
    @Binding var layout: MainWindowView.ItemLayout
    let onPrompt: (Prompt) -> Void
    let onSettings: (() -> Void)?
    let onImport: (ImportChoice) -> Void
    @Environment(\.isTouch) private var isTouch
    @State private var anchor = ShareAnchor()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if let parent = model.parentLocation {
                    Button {
                        go(to: parent)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.left").accessibilityHidden(true)
                                .symbolAtEdge(margin: 1, relativeTo: .body)
                            model.title(of: parent).lineLimit(1)
                        }
                        .frame(minHeight: Theme.Metrics.controlHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.Colors.accent)
                }
                Spacer(minLength: 0)
                Menu {
                    menu
                } label: {
                    HeaderIcon(name: "ellipsis")
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.themeSecondary)
                .fixedSize()
                .shareAnchor(anchor)
                .accessibilityLabel(Text(.mainWindow("Actions")))
                Button {
                    model.lock()
                } label: {
                    HeaderIcon(name: "lock")
                }
                .buttonStyle(.themeSecondary)
                .keyboardShortcut("l")
                .fixedSize()
                .accessibilityLabel(Text(.common("Lock")))
            }
            model.title.font(Theme.Fonts.title).lineLimit(2).accessibilityAddTraits(.isHeader)
        }
        .padding(.horizontal, Theme.Metrics.narrowEdge)
        .padding(.vertical, 10)
        // The gesture for going back in VoiceOver.
        .accessibilityAction(.escape) {
            if let parent = model.parentLocation { go(to: parent) }
        }
    }

    @ViewBuilder private var menu: some View {
        StartSelectingButton(model: model)
        Divider()
        let selected = model.selectedItems
        if !selected.isEmpty {
            ItemMenu(
                model: model, entries: selected, isInTrash: model.location == .trash, onPrompt: onPrompt,
                anchor: anchor)
            Divider()
        }
        if model.location != .trash {
            if isTouch {
                Menu {
                    ImportButtons(onImport: onImport)
                } label: {
                    Label {
                        Text(.mainWindow("Import"))
                    } icon: {
                        Image(systemName: "plus")
                    }
                }
            }
            Button(.mainWindow("New Folder…")) { onPrompt(.newFolder) }
        }
        Picker(selection: $layout) {
            Text(.mainWindow("List")).tag(MainWindowView.ItemLayout.list)
            Text(.mainWindow("Grid")).tag(MainWindowView.ItemLayout.grid)
        } label: {
            Text(.mainWindow("View"))
        }
        SortMenu(model: model)
        if model.location != .trash {
            Button(.mainWindow("Trash"), systemImage: "trash") { go(to: .trash) }
        }
        if let onSettings {
            Divider()
            Button(.settings("Settings"), systemImage: "gearshape", action: onSettings)
        }
    }

    private func go(to location: VaultLocation) {
        Task { await model.go(to: location) }
    }
}
