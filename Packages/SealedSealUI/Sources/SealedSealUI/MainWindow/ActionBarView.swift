import SwiftUI

/// The actions at the bottom of a narrow window, see `ActionBar`.
struct ActionBarView: View {
    let model: VaultBrowser
    @Binding var layout: MainWindowView.ItemLayout
    let onPrompt: (Prompt) -> Void
    let onSettings: (() -> Void)?
    let onImport: (ImportChoice) -> Void
    @Environment(\.isTouch) private var isTouch
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(ShareOut.self) private var shareOut: ShareOut?
    @State private var anchor = ShareAnchor()

    var body: some View {
        let bar = ActionBar(
            for: model, canShareOut: shareOut != nil, hasSettings: onSettings != nil,
            isHeaderTight: typeSize.isAccessibilitySize, isTouch: isTouch)
        Group {
            if typeSize.isAccessibilitySize {
                row(bar, .hidden)
            } else {
                // A text is never cut: when one does not fit, there are only icons.
                ViewThatFits(in: .horizontal) {
                    row(bar, heightClass == .compact ? .besideIcon : .underIcon)
                    row(bar, .hidden)
                }
            }
        }
        .padding(.horizontal, ActionBarRow.edge)
        .padding(.vertical, 2)
        // For the whole bar, because `ViewThatFits` may make a button more than once.
        .shareAnchor(anchor)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.mainWindow("Toolbar")))
    }

    private func row(_ bar: ActionBar, _ text: ActionBarLabel.TextPlace) -> some View {
        ActionBarRow {
            ForEach(bar.items, id: \.self) { item in
                let title = item.title(in: layout)
                ActionBarControl(
                    item: item, bar: bar, model: model, layout: $layout, anchor: anchor, onPrompt: onPrompt,
                    onSettings: onSettings, onImport: onImport
                ) {
                    ActionBarLabel(title: Text(title), icon: item.icon(in: layout), textPlace: text)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(ActionBarButtonStyle(isMain: item == .importItems))
                .disabled(!bar.isEnabled(item))
                .accessibilityLabel(Text(title))
                // A long press shows it large to those who use very large text.
                .accessibilityShowsLargeContentViewer {
                    Label {
                        Text(title)
                    } icon: {
                        Image(systemName: item.icon(in: layout))
                    }
                }
            }
        }
    }
}

/// The button or the menu of one item, without a style.
struct ActionBarControl<Title: View>: View {
    let item: ActionBar.Item
    let bar: ActionBar
    let model: VaultBrowser
    @Binding var layout: MainWindowView.ItemLayout
    /// What the share sheet points to.
    let anchor: ShareAnchor
    let onPrompt: (Prompt) -> Void
    var onSettings: (() -> Void)?
    var onImport: (ImportChoice) -> Void = { _ in }
    @ViewBuilder let label: Title
    @Environment(ShareOut.self) private var shareOut: ShareOut?

    @ViewBuilder var body: some View {
        let selected = model.selectedItems
        let ids = selected.map(\.id)
        switch item {
        case .importItems:
            Menu {
                ImportButtons(onImport: onImport)
            } label: {
                label
            }
        case .newFolder:
            Button {
                onPrompt(.newFolder)
            } label: {
                label
            }
        case .sort:
            Menu {
                SortChoices(model: model)
            } label: {
                label
            }
        case .layout:
            Button {
                layout = layout.other
            } label: {
                label
            }
        case .share:
            Button {
                shareOut?.ask(selected, from: anchor)
            } label: {
                label
            }
        case .move:
            Button {
                onPrompt(.move(ids))
            } label: {
                label
            }
        case .keep:
            Menu {
                ItemModeChoice(model: model, entries: selected)
            } label: {
                label
            }
        case .moveToTrash:
            Button {
                Task { await model.moveToTrash(ids) }
            } label: {
                label
            }
        case .restore:
            Button {
                Task { await model.restore(ids) }
            } label: {
                label
            }
        case .deletePermanently:
            Button {
                onPrompt(.deletePermanently(ids))
            } label: {
                label
            }
        case .emptyTrash:
            EmptyTrashButton(model: model, onPrompt: onPrompt) { label }
        case .select, .done:
            // One button, so that VoiceOver stays on it.
            Button {
                if model.isSelecting { model.endSelecting() } else { model.startSelecting() }
            } label: {
                label
            }
        case .more:
            Menu {
                more(bar.more)
            } label: {
                label
            }
        }
    }

    @ViewBuilder private func more(_ more: ActionBar.More) -> some View {
        if more.hasSearch {
            Button(.mainWindow("Search"), systemImage: "magnifyingglass") { model.openSearch() }
            Divider()
        }
        if !more.itemActions.isEmpty {
            ItemMenu(
                model: model, entries: model.selectedItems, isInTrash: model.location == .trash, onPrompt: onPrompt,
                anchor: anchor, only: more.itemActions)
            if more.hasTrash || more.hasSettings { Divider() }
        }
        if more.hasTrash {
            Button(.mainWindow("Trash"), systemImage: "trash") { Task { await model.go(to: .trash) } }
        }
        if more.hasSettings, let onSettings {
            Button(.settings("Settings"), systemImage: "gearshape", action: onSettings)
        }
    }
}

/// Every item gets the width it needs and an equal part of the rest, so a long text does not lose to a short one.
struct ActionBarRow: Layout {
    /// From the edge of the window to the first item.
    static let edge: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let needed = sizes.map(\.width).reduce(0, +)
        let offered = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        // Never more than offered, which would move the whole content of the window.
        return CGSize(width: offered ?? needed, height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = subviews.map { $0.sizeThatFits(.unspecified).width }
        let rest = (bounds.width - widths.reduce(0, +)) / CGFloat(max(1, widths.count))
        var left = bounds.minX
        for (view, width) in zip(subviews, widths) {
            let size = ProposedViewSize(width: width + rest, height: bounds.height)
            view.place(at: CGPoint(x: left, y: bounds.minY), proposal: size)
            left += width + rest
        }
    }
}

/// An icon with a short text, large enough for a finger.
struct ActionBarLabel: View {
    enum TextPlace { case underIcon, besideIcon, hidden }

    let title: Text
    let icon: String
    let textPlace: TextPlace
    /// Tests on the Mac give it the size of the text on iPhone.
    var font = Theme.Fonts.barLabel

    var body: some View {
        let layout =
            textPlace == .besideIcon ? AnyLayout(HStackLayout(spacing: 5)) : AnyLayout(VStackLayout(spacing: 2))
        layout {
            Image(systemName: icon).font(Theme.Fonts.barIcon)
                // All icons have the same middle. Larger ones would not fit next to each other.
                .frame(minWidth: 24, minHeight: 24)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            if textPlace != .hidden { title.font(font).lineLimit(1).fixedSize() }
        }
        .padding(.horizontal, 4)
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
        .contentShape(Rectangle())
    }
}

struct ActionBarButtonStyle: ButtonStyle {
    /// In the accent color.
    let isMain: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isMain ? Theme.Colors.accent : Theme.Colors.textPrimary)
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
    }
}

extension View {
    /// Whether the keyboard on the screen is open. The Mac has none.
    @ViewBuilder func watchesKeyboard(_ isOpen: Binding<Bool>) -> some View {
        #if os(iOS)
        onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            isOpen.wrappedValue = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            isOpen.wrappedValue = false
        }
        #else
        self
        #endif
    }
}
