import SealedSealCore
import SwiftUI

/// The picture the user chose for a folder, with a small icon of a folder in its corner. Drawn in the units of
/// `ItemIcon`. VoiceOver does not read it.
struct FolderPictureView: View {
    /// What is drawn: the picture and the part of the small folder that sticks out.
    private static let bounds = CGRect(x: 2, y: 5, width: 32.8, height: 27.2)
    private static let picture = CGRect(x: 2, y: 5, width: 32, height: 26)
    private static let badge = CGRect(x: 21.3, y: 22, width: 13.5, height: 10.2)
    /// Cut out of the picture, so the gap has the color of any background, also of a selected row.
    private static let gap = Path(
        roundedRect: badge.insetBy(dx: -1.6, dy: -1.6), cornerRadius: 2.9, style: .circular)

    let image: CGImage
    /// The longer side.
    let side: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let scale = side / Self.bounds.width
        Canvas { context, _ in
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -Self.bounds.minX, y: -Self.bounds.minY)
            context.drawLayer { layer in
                layer.clip(to: Path(roundedRect: Self.picture, cornerRadius: 3.2, style: .circular))
                layer.clip(to: Self.gap, options: .inverse)
                layer.draw(Image(decorative: image, scale: 1), in: filled)
            }
            context.translateBy(x: Self.badge.minX, y: Self.badge.minY)
            ItemIcon.folder.draw(in: context, size: Self.badge.size, isContrastIncreased: contrast == .increased)
        }
        .frame(width: side, height: Self.bounds.height * scale)
        .accessibilityHidden(true)
    }

    /// The middle of the image fills the place of the picture.
    private var filled: CGRect {
        let (width, height) = (CGFloat(image.width), CGFloat(image.height))
        let scale = max(Self.picture.width / width, Self.picture.height / height)
        return CGRect(
            x: Self.picture.midX - width * scale / 2, y: Self.picture.midY - height * scale / 2,
            width: width * scale, height: height * scale)
    }
}

/// Chooses the picture of a folder among the photos and videos in it and in its subfolders. Shows only the thumbnails
/// that are on this device, so nothing is downloaded.
struct PictureSheet: View {
    let model: VaultBrowser
    let folder: FileID
    /// Gets `nil` when the user cancels.
    let onFinish: (FileID?) -> Void
    /// `nil` until they are known.
    @State private var sources: [CatalogEntry]?
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(.mainWindow("Choose a Picture")).font(Theme.Fonts.title).accessibilityAddTraits(.isHeader)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: isTouch ? 96 : 112), spacing: 8)], spacing: 8) {
                    ForEach(sources ?? [], id: \.id) { entry in
                        PictureChoice(model: model, entry: entry) { onFinish(entry.id) }
                    }
                }
            }
            .overlay {
                // They can go away while the sheet is open.
                if sources?.isEmpty == true {
                    Text(.mainWindow("No photos or videos")).foregroundStyle(Theme.Colors.textSecondary)
                }
            }
            .frame(height: isTouch ? nil : 380)
            Button(.common("Cancel")) { onFinish(nil) }
                .buttonStyle(.themeSecondary)
                .keyboardShortcut(.cancelAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .sheetStyle(width: 560)
        .task(id: model.revision) {
            let found = await FolderPictures.sources(in: folder, of: model.tree)
            if !Task.isCancelled { sources = found }
        }
    }
}

/// One photo or video in the sheet, in the shape the picture of a folder has.
private struct PictureChoice: View {
    let model: VaultBrowser
    let entry: CatalogEntry
    let onChoose: () -> Void
    /// Held only while it is on the screen.
    @State private var image: CGImage?

    var body: some View {
        let image = image ?? model.thumbnails.cached(entry.id, .tile)
        Button(action: onChoose) {
            Theme.Colors.control
                .aspectRatio(32 / 26, contentMode: .fit)
                .overlay {
                    if let image {
                        Image(decorative: image, scale: 1).resizable().scaledToFill()
                    } else {
                        ItemIconView(icon: ItemIcon(entry), side: 36)
                    }
                }
                .overlay { if image != nil, entry.kind == .video { VideoMark(size: 12) } }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // There is nothing to make the picture from.
        .disabled(image == nil)
        .accessibilityLabel(Text(verbatim: entry.name))
        .help(Text(verbatim: entry.name))
        .task(id: [model.thumbnailVersion, model.pictureVersion]) {
            let loaded = await model.thumbnail(of: entry, .tile)
            if !Task.isCancelled { self.image = loaded }
        }
        .onDisappear { self.image = nil }
    }
}

/// Looks for photos and videos in the whole tree, where every folder comes before what is in it.
enum FolderPictures {
    /// Those in the folder and in all folders under it, the newest first. Outside the main actor.
    @concurrent static func sources(in folder: FileID, of tree: [PlacedEntry]) async -> [CatalogEntry] {
        var inside: Set<FileID> = [folder]
        var found: [CatalogEntry] = []
        for item in tree {
            guard let parent = item.parent, inside.contains(parent) else { continue }
            if item.entry.kind == .folder { inside.insert(item.entry.id) }
            if item.entry.kind.isPicture { found.append(item.entry) }
        }
        // Those from the same time stay in the order of the tree.
        return found.enumerated().sorted { first, second in
            let (date, other) = (first.element.shownDate, second.element.shownDate)
            return date == other ? first.offset < second.offset : date > other
        }.map(\.element)
    }

    /// The folders with at least one, also deeper.
    static func foldersWithSources(in tree: [PlacedEntry]) -> Set<FileID> {
        var result: Set<FileID> = []
        for item in tree.reversed() {
            if let parent = item.parent, item.entry.kind.isPicture || result.contains(item.entry.id) {
                result.insert(parent)
            }
        }
        return result
    }
}

extension EntryKind {
    fileprivate var isPicture: Bool { self == .photo || self == .video }
}

extension VaultBrowser {
    /// Makes the picture of the folder from the thumbnail of a photo or a video; `nil` brings the icon back.
    func setPicture(of folder: FileID, from source: FileID?) async {
        await change {
            var image: CGImage?
            if let source {
                if let data = try await service.thumbnail(of: source) {
                    image = await Thumbnails.decode(data, maximumSide: 512)
                }
                guard image != nil else { throw VaultError.sourceUnreadable }
            }
            try await service.setPicture(image, ofFolder: folder)
            thumbnailsDidChange()
        }
    }

    /// Asks again which folders have a picture, after pictures came or changed.
    func updateFoldersWithPicture() {
        pictureQuery?.cancel()
        pictureQuery = Task {
            guard !Task.isCancelled,
                let found = try? await service.foldersWithPicture(among: folders.map(\.id)),
                !Task.isCancelled, !isLocked
            else { return }
            foldersWithPicture = found
        }
    }
}
