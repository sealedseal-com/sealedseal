import SwiftUI

/// The header while the user selects items by touch. In a narrow window the actions are in `ActionBarView`.
struct SelectionHeaderView: View {
    let model: VaultBrowser
    let onPrompt: (Prompt) -> Void
    @Environment(\.isNarrow) private var isNarrow
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        content
            // The gesture for going back in VoiceOver.
            .accessibilityAction(.escape) { model.endSelecting() }
    }

    @ViewBuilder private var content: some View {
        if isNarrow {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    if !typeSize.isAccessibilitySize { done }
                    Spacer(minLength: 0)
                    // At the same place as in the ordinary header.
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
                // Very large text does not fit next to the buttons.
                if typeSize.isAccessibilitySize {
                    done
                    SelectionTitle(count: model.selection.count)
                    SelectAllButton(model: model)
                } else {
                    HStack(spacing: 12) {
                        SelectionTitle(count: model.selection.count).frame(maxWidth: .infinity, alignment: .leading)
                        SelectAllButton(model: model)
                    }
                }
            }
            .padding(.horizontal, Theme.Metrics.narrowEdge)
            .padding(.vertical, 10)
        } else {
            HStack(spacing: 12) {
                SelectionTitle(count: model.selection.count)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
                SelectAllButton(model: model).fixedSize()
                SelectionMenu(model: model, onPrompt: onPrompt)
                Button(.mainWindow("Done")) { model.endSelecting() }.buttonStyle(.themePrimary).fixedSize()
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 16)
        }
    }

    private var done: some View {
        Button {
            model.endSelecting()
        } label: {
            Text(.mainWindow("Done")).font(Theme.Fonts.bodyEmphasized)
                .frame(minHeight: Theme.Metrics.controlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.Colors.accent)
    }
}

/// The number of selected items instead of the name of the folder. VoiceOver says every change.
struct SelectionTitle: View {
    let count: Int

    var body: some View {
        Text(title).font(Theme.Fonts.title).accessibilityAddTraits(.isHeader)
            .onChange(of: count, initial: true) {
                var announcement = AttributedString(localized: title)
                // After the state of the item that was tapped.
                announcement.accessibilitySpeechAnnouncementPriority = .low
                AccessibilityNotification.Announcement(announcement).post()
            }
    }

    private var title: LocalizedStringResource { .mainWindow("\(count) selected") }
}

/// The actions on the selected items in a wide window.
struct SelectionMenu: View {
    let model: VaultBrowser
    let onPrompt: (Prompt) -> Void
    @State private var anchor = ShareAnchor()

    var body: some View {
        let selected = model.selectedItems
        Menu {
            ItemMenu(
                model: model, entries: selected, isInTrash: model.location == .trash, onPrompt: onPrompt,
                anchor: anchor)
        } label: {
            HeaderIcon(name: "ellipsis")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.themeSecondary)
        .fixedSize()
        .shareAnchor(anchor)
        .disabled(selected.isEmpty)
        .accessibilityLabel(Text(.mainWindow("Actions")))
    }
}

struct SelectAllButton: View {
    let model: VaultBrowser

    var body: some View {
        Button(.mainWindow("Select All")) { model.selectAll() }
            .buttonStyle(.themeSecondary)
            .keyboardShortcut("a")
            .disabled(model.selection.count == model.items.count)
    }
}

/// In the header of a narrow window.
struct SelectButton: View {
    let model: VaultBrowser

    var body: some View {
        Button {
            model.startSelecting()
        } label: {
            HeaderIcon(name: "checkmark.circle")
        }
        .buttonStyle(.themeSecondary)
        .fixedSize()
        .disabled(model.items.isEmpty)
        .accessibilityLabel(Text(.mainWindow("Select")))
    }
}

/// In the menu of a wide header.
struct StartSelectingButton: View {
    let model: VaultBrowser

    var body: some View {
        Button(.mainWindow("Select"), systemImage: "checkmark.circle") { model.startSelecting() }
            .disabled(model.items.isEmpty)
    }
}

/// Whether the item is selected, shown only in the mode for selecting. VoiceOver has the trait of the item.
struct SelectionMark: View {
    let isSelected: Bool
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .font(isTouch ? Theme.Fonts.title : Theme.Fonts.rowMark)
            .foregroundStyle(isSelected ? Theme.Colors.accent : Theme.Colors.textSecondary)
            .accessibilityHidden(true)
    }
}
