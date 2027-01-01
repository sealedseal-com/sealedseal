import SwiftUI

/// The top of a narrow window: the way back, the name of the open folder, Search, Select and Lock. The
/// other actions are in `ActionBarView`.
struct NarrowHeaderView: View {
    let model: VaultBrowser
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if model.search.isOpen {
                    if !typeSize.isAccessibilitySize { CancelSearchButton(model: model) }
                } else if let parent = model.parentLocation {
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
                // Very large text has no room for it, so it is in the menu More at the bottom.
                if model.canSearch, !model.search.isOpen, !typeSize.isAccessibilitySize {
                    SearchButton(model: model)
                }
                SelectButton(model: model)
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
            if model.search.isOpen {
                if typeSize.isAccessibilitySize { CancelSearchButton(model: model) }
                VaultSearchField(model: model)
            } else {
                model.title.font(Theme.Fonts.title).lineLimit(2).accessibilityAddTraits(.isHeader)
            }
        }
        .padding(.horizontal, Theme.Metrics.narrowEdge)
        .padding(.vertical, 10)
        // The gesture for going back in VoiceOver.
        .accessibilityAction(.escape) {
            if model.search.isOpen {
                model.endSearch()
            } else if let parent = model.parentLocation {
                go(to: parent)
            }
        }
    }

    private func go(to location: VaultLocation) {
        Task { await model.go(to: location) }
    }
}
