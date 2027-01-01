import SealedSealCore
import SwiftUI

/// What an import did, and the question about the originals. Keeping them is the default.
struct ImportOutcomeView: View {
    let model: VaultBrowser
    let outcome: ImportOutcome
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(.mainWindow("\(outcome.importedCount) files imported")).font(Theme.Fonts.title)
            if !outcome.failures.isEmpty {
                Text(.mainWindow("\(outcome.failures.count) files were not imported:"))
                    .font(Theme.Fonts.bodyEmphasized)
                    .foregroundStyle(Theme.Colors.error)
                ViewThatFits(in: .vertical) {
                    failures
                    ScrollView { failures }
                }
                .frame(maxHeight: 220)
                .fixedSize(horizontal: false, vertical: true)
            }
            let keptFolders = outcome.folders.filter { $0.state != .complete }
            if !keptFolders.isEmpty {
                Text(.mainWindow("These folders stay where they are:")).font(Theme.Fonts.bodyEmphasized)
                ViewThatFits(in: .vertical) {
                    rows(of: keptFolders)
                    ScrollView { rows(of: keptFolders) }
                }
                .frame(maxHeight: 120)
                .fixedSize(horizontal: false, vertical: true)
            }
            // iPhone and iPad have no Trash, so the originals of files stay without a question.
            if !outcome.photos.isEmpty {
                PhotoOriginalsView(model: model, outcome: outcome)
            } else if !outcome.hasOriginalsToTrash || isTouch {
                Button(.common("OK")) { model.keepOriginals() }
                    .buttonStyle(.themePrimary)
                    .keyboardShortcut(.defaultAction)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                Text(
                    .mainWindow(
                        "Delete the originals? They move to the Trash of this Mac and stay readable there until you empty it."
                    )
                )
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Spacer()
                    Button(.mainWindow("Move Originals to Trash")) { Task { await model.moveOriginalsToTrash() } }
                        .buttonStyle(.themeSecondary)
                    Button(.mainWindow("Keep Originals")) { model.keepOriginals() }
                        .buttonStyle(.themePrimary)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .sheetStyle(width: 480)
    }

    private var failures: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(outcome.failures) { row($0.fileName, $0.error.message) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func rows(of folders: [ImportedFolder]) -> some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(Array(folders.enumerated()), id: \.offset) { _, folder in
                row(folder.original.url.lastPathComponent, reason(for: folder.state))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func reason(for state: ImportedFolder.State) -> LocalizedStringResource {
        switch state {
        case .changed: .mainWindow("It changed during the import or could not be read again.")
        case .cancelled: .mainWindow("You cancelled before it was checked for changes.")
        case .unchecked, .complete, .incomplete: .mainWindow("Not everything in it was imported.")
        }
    }

    private func row(_ name: String, _ message: LocalizedStringResource) -> some View {
        ImportResultRow(name: name, message: message)
    }
}

struct ImportResultRow: View {
    let name: String
    let message: LocalizedStringResource

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: name).lineLimit(1).truncationMode(.middle)
            Text(message)
                .foregroundStyle(Theme.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Asks for the name of an item. A sheet, because an alert can hold only an ordinary field, which allows copying.
struct NameSheet: View {
    let title: LocalizedStringResource
    let action: LocalizedStringResource
    @State var name: String
    /// Gets `nil` when the user cancels.
    let onFinish: (String?) -> Void
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        if isTouch {
            // Above the keyboard in landscape there is not enough height.
            ScrollView { form }
                .defaultScrollAnchor(.center, for: .alignment)
                .scrollBounceBehavior(.basedOnSize)
                .background(Theme.Colors.background)
        } else {
            form
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(Theme.Fonts.title).accessibilityAddTraits(.isHeader)
            field
                .padding(.horizontal, 12)
                .frame(height: Theme.Metrics.controlHeight)
                .background(Theme.Colors.control, in: shape)
                .overlay(shape.strokeBorder(Theme.Colors.controlBorder))
            HStack(spacing: 12) {
                Spacer()
                Button(.common("Cancel")) { onFinish(nil) }
                    .buttonStyle(.themeSecondary)
                    .keyboardShortcut(.cancelAction)
                Button(action, action: submit)
                    .buttonStyle(.themePrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.isEmpty)
            }
        }
        .sheetStyle(width: 400)
    }

    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius) }

    private var field: some View {
        ProtectedSearchField(
            text: $name, prompt: .mainWindow("Name"), focus: ProtectedSearchField.Focus(), isFocusedAtStart: true,
            onSubmit: submit, onCancel: { onFinish(nil) })
    }

    private func submit() {
        if !name.isEmpty { onFinish(name) }
    }
}

/// Chooses the folder to move items into.
struct MoveSheet: View {
    struct Target {
        /// `nil` is the top level of the vault.
        let folder: FileID?
    }

    private static let iconSide: CGFloat = 20

    let folders: [FolderNode]
    /// Gets `nil` when the user cancels.
    let onFinish: (Target?) -> Void
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(.mainWindow("Move to")).font(Theme.Fonts.title)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    row(Text(.mainWindow("Vault")), depth: 0) {
                        Image(systemName: "tray").foregroundStyle(Theme.Colors.textSecondary)
                            .accessibilityHidden(true)
                    } action: {
                        onFinish(Target(folder: nil))
                    }
                    ForEach(folders) { folder in
                        row(Text(verbatim: folder.entry.name), depth: folder.depth + 1) {
                            ItemIconView(icon: .folder, side: Self.iconSide)
                        } action: {
                            onFinish(Target(folder: folder.id))
                        }
                    }
                }
            }
            .frame(height: isTouch ? nil : 300)
            Button(.common("Cancel")) { onFinish(nil) }
                .buttonStyle(.themeSecondary)
                .keyboardShortcut(.cancelAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .sheetStyle(width: 400)
    }

    private func row(
        _ name: Text, depth: Int, @ViewBuilder icon: () -> some View, action: @escaping () -> Void
    ) -> some View {
        let icon = icon()
        return Button(action: action) {
            HStack(spacing: 8) {
                icon.frame(width: Self.iconSide)
                name.lineLimit(1)
            }
            .padding(.leading, 8 + CGFloat(min(depth, 7)) * 20)
            .frame(maxWidth: .infinity, minHeight: isTouch ? 44 : 32, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(Text(.mainWindow("Level \(depth + 1)")))
    }
}

extension View {
    fileprivate func sheetStyle(width: CGFloat) -> some View {
        modifier(SheetStyle(width: width))
    }
}

private struct SheetStyle: ViewModifier {
    let width: CGFloat
    @Environment(\.isTouch) private var isTouch

    func body(content: Content) -> some View {
        content
            .font(Theme.Fonts.body)
            .foregroundStyle(Theme.Colors.textPrimary)
            .padding(24)
            // The system decides about the size of a sheet on iPhone and iPad.
            .frame(width: isTouch ? nil : width)
            .background(Theme.Colors.background)
    }
}
