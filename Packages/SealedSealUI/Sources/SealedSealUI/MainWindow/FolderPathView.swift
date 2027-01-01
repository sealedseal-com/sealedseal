import SwiftUI

struct HeaderFonts {
    var path = Theme.Fonts.caption
    var title = Theme.Fonts.title
}

extension EnvironmentValues {
    /// Tests on the Mac give the sizes of the text on iPad.
    @Entry var headerFonts = HeaderFonts()
}

/// The name of what is open in the header of a wide window, with the path to it.
struct HeaderTitle: View {
    let model: VaultBrowser
    @Environment(\.headerFonts) private var fonts

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            let path = model.isShowingResults ? [] : model.currentPath
            if !path.isEmpty { FolderPathView(model: model, path: path).font(fonts.path) }
            (model.resultsTitle.map { Text($0) } ?? model.title)
                .font(fonts.title).tracking(-0.22).accessibilityAddTraits(.isHeader)
                // The targets of the path reach over it.
                .allowsHitTesting(false)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
    }
}

/// The folders above the open one. Each opens on a click or a tap and takes dropped items. The folders for which there
/// is no room are in a menu at the start; the direct parent is always visible.
struct FolderPathView: View {
    /// A longer path has the menu always, because every length that may be shown is a view of its own.
    static let longest = 10

    let model: VaultBrowser
    /// From the top level down, never empty.
    let path: [FolderNode]
    @Environment(\.isTouch) private var isTouch

    /// Around each text, for an easier click, tap or drop. It takes no room in the header. Next to each other the targets
    /// stay within the separator. For a finger they are 44 points high with every size of the text: they reach up to
    /// the edge of the header and down over the title, which does nothing.
    private var margins: EdgeInsets {
        isTouch
            ? EdgeInsets(top: 15, leading: 5, bottom: 15, trailing: 5)
            : EdgeInsets(top: 3, leading: 3, bottom: 3, trailing: 3)
    }

    /// The three dots are narrow, so for a finger their target also takes the empty edge of the header.
    private var menuMargins: EdgeInsets {
        var margins = margins
        if isTouch { margins.leading = HeaderView.edge }
        return margins
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            ForEach(Array(stride(from: min(path.count, Self.longest), to: 0, by: -1)), id: \.self) { count in
                row(shown: path.suffix(count), hidden: path.dropLast(count))
            }
        }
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
                    PathLabel(text: Text(verbatim: "…"), margins: menuMargins)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .fixedSize()
                .padding(menuMargins.negated)
                .accessibilityLabel(Text(.mainWindow("Folders Above")))
                .help(Text(.mainWindow("Folders Above")))
                separator
            }
            ForEach(shown) { folder in
                Button {
                    open(folder)
                } label: {
                    PathLabel(text: Text(verbatim: folder.entry.name), margins: margins)
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: folder.entry.name))
                .dropsIntoFolder(folder.id, of: model)
                .padding(margins.negated)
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
    let text: Text
    let margins: EdgeInsets
    @State private var isUnderPointer = false

    var body: some View {
        text
            .underline(isUnderPointer)
            .truncationMode(.middle)
            .padding(margins)
            .contentShape(Rectangle())
            .onHover { isUnderPointer = $0 }
    }
}

extension EdgeInsets {
    fileprivate var negated: EdgeInsets {
        EdgeInsets(top: -top, leading: -leading, bottom: -bottom, trailing: -trailing)
    }
}
