import SwiftUI

/// The folders above the open one, in the header on the Mac. Each opens on a click and takes dropped items. The folders
/// for which there is no room are in a menu at the start; the direct parent is always visible.
struct FolderPathView: View {
    /// A longer path has the menu always, because every length that may be shown is a view of its own.
    static let longest = 10

    let model: VaultBrowser
    /// From the top level down, never empty.
    let path: [FolderNode]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Array(stride(from: min(path.count, Self.longest), to: 0, by: -1)), id: \.self) { count in
                row(shown: path.suffix(count), hidden: path.dropLast(count))
            }
        }
        .font(Theme.Fonts.caption)
        .foregroundStyle(Theme.Colors.textSecondary)
        .lineLimit(1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(.mainWindow("Path")))
    }

    private func row(shown: ArraySlice<FolderNode>, hidden: ArraySlice<FolderNode>) -> some View {
        HStack(spacing: 0) {
            if !hidden.isEmpty {
                Menu {
                    FolderPathMenu(model: model, folders: Array(hidden))
                } label: {
                    PathLabel(text: Text(verbatim: "…"))
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .fixedSize()
                .padding(-PathLabel.margin)
                .accessibilityLabel(Text(.mainWindow("Folders Above")))
                .help(Text(.mainWindow("Folders Above")))
                separator
            }
            ForEach(shown) { folder in
                Button {
                    open(folder)
                } label: {
                    PathLabel(text: Text(verbatim: folder.entry.name))
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: folder.entry.name))
                .dropsIntoFolder(folder.id, of: model)
                .padding(-PathLabel.margin)
                if folder.id != shown.last?.id { separator }
            }
        }
    }

    private var separator: some View {
        Text(verbatim: " / ").fixedSize().accessibilityHidden(true)
    }

    private func open(_ folder: FolderNode) {
        Task { await model.go(to: .folder(folder.id)) }
    }
}

/// The folders for which there is no room in the path.
struct FolderPathMenu: View {
    let model: VaultBrowser
    let folders: [FolderNode]

    var body: some View {
        ForEach(folders) { folder in
            Button {
                Task { await model.go(to: .folder(folder.id)) }
            } label: {
                Text(verbatim: folder.entry.name)
            }
        }
    }
}

/// Looks like a plain text until the pointer is over it.
private struct PathLabel: View {
    /// Around the text, for an easier click or drop. It takes no room in the path.
    static let margin: CGFloat = 3

    let text: Text
    @State private var isUnderPointer = false

    var body: some View {
        text
            .underline(isUnderPointer)
            .truncationMode(.middle)
            .padding(Self.margin)
            .contentShape(Rectangle())
            .onHover { isUnderPointer = $0 }
    }
}
