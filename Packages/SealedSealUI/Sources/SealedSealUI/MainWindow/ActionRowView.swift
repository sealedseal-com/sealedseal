import SwiftUI

/// The actions on the items under the header on the Mac, see `ActionBar`. Always there, so that the list does not move
/// when the selection changes.
struct ActionRowView: View {
    let model: VaultBrowser
    let onPrompt: (Prompt) -> Void
    @State private var anchor = ShareAnchor()

    var body: some View {
        let bar = ActionBar(rowFor: model)
        // A text is never cut: when one does not fit, there are only icons.
        ViewThatFits(in: .horizontal) {
            row(bar, hasTexts: true)
            row(bar, hasTexts: false)
        }
        .padding(.horizontal, ActionRowLabel.edge)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity)
        .background {
            // Not on the button, which `ViewThatFits` may make more than once.
            if model.isSelecting {
                Button("") { model.cancelByEscape() }.keyboardShortcut(.cancelAction).opacity(0)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.mainWindow("Toolbar")))
    }

    private func row(_ bar: ActionBar, hasTexts: Bool) -> some View {
        ActionRow(items: bar.items) { item in
            let title = item.rowTitle
            ActionBarControl(
                item: item, bar: bar, model: model, layout: .constant(.list), anchor: anchor, onPrompt: onPrompt
            ) {
                ActionRowLabel(title: Text(title), icon: item.icon(in: .list), hasText: hasTexts)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(ActionBarButtonStyle(isMain: item == .done))
            .disabled(!bar.isEnabled(item))
            .fixedSize()
            .accessibilityLabel(Text(title))
            .help(Text(title))
        }
    }
}

extension ActionBar.Item {
    var rowTitle: LocalizedStringResource { self == .sort ? .mainWindow("Sort (action)") : title(in: .list) }
}

/// Selecting, a divider and the actions from the left, the order at the right end.
struct ActionRow<Control: View>: View {
    let items: [ActionBar.Item]
    @ViewBuilder let control: (ActionBar.Item) -> Control

    var body: some View {
        HStack(spacing: 2) {
            // Outside of the loop, so that Select and Done are one button.
            if let first = items.first { control(first) }
            Theme.Colors.controlBorder.frame(width: 1, height: 18).padding(.horizontal, 5)
            ForEach(items.dropFirst().filter { $0 != .sort }, id: \.self) { control($0) }
            Spacer(minLength: 0)
            if items.contains(.sort) { control(.sort) }
        }
    }
}

struct ActionRowLabel: View {
    /// With the padding of the first item, its icon starts where the title in the header does.
    static let edge: CGFloat = 20
    private static let padding: CGFloat = 8

    let title: Text
    let icon: String
    let hasText: Bool

    var body: some View {
        HStack(spacing: 6) {
            // All icons take the same width, so the texts do not depend on them.
            Image(systemName: icon).font(Theme.Fonts.barIcon).frame(width: 20)
            if hasText { title.font(Theme.Fonts.body).lineLimit(1).fixedSize() }
        }
        .padding(.horizontal, Self.padding)
        .frame(minHeight: 30)
        .contentShape(Rectangle())
    }
}
