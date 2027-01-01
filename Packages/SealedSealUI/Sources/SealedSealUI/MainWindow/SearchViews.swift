import SealedSealCore
import SwiftUI

/// The field for the search in the whole vault.
struct VaultSearchField: View {
    let model: VaultBrowser
    @State private var focus = ProtectedSearchField.Focus()
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.Colors.textSecondary)
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .accessibilityHidden(true)
            // With a text it comes back from a viewer, and the keyboard would hide the results.
            ProtectedSearchField(
                text: Binding(get: { model.search.text }, set: { model.search(for: $0) }),
                prompt: .mainWindow("Search"), focus: focus, isFocusedAtStart: isTouch && model.search.text.isEmpty,
                onSubmit: {}, onCancel: { model.cancelByEscape() })
            // iPhone and iPad have Cancel next to the field.
            if !isTouch, !model.search.text.isEmpty {
                Button {
                    model.endSearch()
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.Colors.textSecondary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                // Also when a result has the focus and not the field.
                .keyboardShortcut(model.isSelecting ? nil : .cancelAction)
                .accessibilityLabel(Text(.mainWindow("Clear Search")))
                .help(Text(.mainWindow("Clear Search")))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: Theme.Metrics.controlHeight)
        .background(Theme.Colors.control, in: RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius))
        .background {
            Button("") { focus.take() }.keyboardShortcut("f").opacity(0).accessibilityHidden(true)
        }
    }
}

/// Opens the field on iPhone and iPad.
struct SearchButton: View {
    let model: VaultBrowser

    var body: some View {
        Button {
            model.openSearch()
        } label: {
            HeaderIcon(name: "magnifyingglass")
        }
        .buttonStyle(.themeSecondary)
        .keyboardShortcut("f")
        .fixedSize()
        .accessibilityLabel(Text(.mainWindow("Search")))
    }
}

/// Closes the field on iPhone and iPad.
struct CancelSearchButton: View {
    let model: VaultBrowser

    var body: some View {
        Button {
            model.endSearch()
        } label: {
            Text(.common("Cancel")).lineLimit(1)
                .frame(minHeight: Theme.Metrics.controlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.Colors.accent)
        .keyboardShortcut(.cancelAction)
    }
}

/// The folder a result is in; nothing outside of the results.
struct ResultPlace: View {
    let model: VaultBrowser
    let entry: CatalogEntry

    var body: some View {
        if let names = model.folderNames(above: entry.id) {
            (names.isEmpty ? Text(.mainWindow("Vault")) : Text(verbatim: names.joined(separator: " / ")))
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
                .lineLimit(1)
                // The nearest folder says the most.
                .truncationMode(.head)
        }
    }
}

extension VaultBrowser {
    /// The number of results, for the header of a wide window and for VoiceOver.
    var resultsTitle: LocalizedStringResource? {
        search.results.map { $0.isEmpty ? .mainWindow("Nothing found") : .mainWindow("\($0.count) results") }
    }
}

/// VoiceOver says the number of results, but only when the user has stopped typing.
struct ResultsAnnouncement: ViewModifier {
    private struct Change: Equatable {
        let text: String
        let count: Int?
    }

    let model: VaultBrowser

    func body(content: Content) -> some View {
        content.task(id: Change(text: model.search.text, count: model.search.results?.count)) {
            guard model.isShowingResults else { return }
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let title = model.resultsTitle else { return }
            var announcement = AttributedString(localized: title)
            // After the letter that was typed.
            announcement.accessibilitySpeechAnnouncementPriority = .low
            AccessibilityNotification.Announcement(announcement).post()
        }
    }
}
