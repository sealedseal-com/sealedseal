import SealedSealCore
import SwiftUI

/// The thumbnail of a file or the picture of a folder in a row or a tile. The icon of its type until it is loaded, and
/// when there is none.
struct ItemPicture: View {
    let model: VaultBrowser
    let entry: CatalogEntry
    let size: Thumbnails.Size
    /// Held only while it is on the screen: a lazy stack keeps the state of every row that was ever shown.
    @State private var image: CGImage?
    /// The `pictureVersion` the picture is from.
    @State private var version = 0
    @Environment(\.isTouch) private var isTouch

    /// The side of the square in a row.
    static func rowSide(isTouch: Bool) -> CGFloat { isTouch ? 36 : 28 }
    /// The longer side of an icon in a tile. A thumbnail may be larger.
    private static let tileIconSide: CGFloat = 72

    private var iconSide: CGFloat { size == .row ? Self.rowSide(isTouch: isTouch) : Self.tileIconSide }
    /// A folder in the trash keeps its icon.
    private var showsImage: Bool { entry.kind != .folder || model.location != .trash }

    var body: some View {
        // The container stays the same when the content changes, so it does not disappear and load again.
        ZStack {
            if showsImage, let image = image ?? model.thumbnails.cached(entry.id, size) {
                switch size {
                case _ where entry.kind == .folder: FolderPictureView(image: image, side: iconSide)
                case .row: row(image)
                case .tile: tile(image)
                }
            } else {
                ItemIconView(icon: ItemIcon(entry), side: iconSide)
            }
        }
        // On iPhone and iPad a narrow icon starts at the same edge as everything above and under it.
        .frame(
            width: size == .row ? Self.rowSide(isTouch: isTouch) : nil,
            height: size == .row ? Self.rowSide(isTouch: isTouch) : 96,
            alignment: size == .row && isTouch ? .leading : .center
        )
        .accessibilityHidden(true)
        .task(id: [model.revision, model.thumbnailVersion, model.pictureVersion]) {
            let current = model.pictureVersion
            guard showsImage, image == nil || version != current else { return }
            let loaded = await model.thumbnail(of: entry, size)
            if !Task.isCancelled { (image, version) = (loaded, current) }
        }
        .onDisappear { image = nil }
    }

    private func row(_ image: CGImage) -> some View {
        let side = Self.rowSide(isTouch: isTouch)
        return Image(decorative: image, scale: 1).resizable().scaledToFill()
            .frame(width: side, height: side)
            .overlay { if entry.kind == .video { VideoMark(size: 8) } }
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }

    /// The whole picture, so that a page or a panorama can be recognized.
    private func tile(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 1).resizable().scaledToFit()
            .overlay { if entry.kind == .video { VideoMark(size: 14) } }
            .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

/// Tells a video from a photo. Readable on any picture.
struct VideoMark: View {
    let size: CGFloat

    var body: some View {
        Image(systemName: "play.fill").font(.system(size: size))
            .foregroundStyle(.white)
            .padding(size / 2)
            .background(.black.opacity(0.6), in: Circle())
    }
}

/// What is seen under the pointer while items are dragged. It can leave the window, so it shows neither names nor
/// thumbnails.
struct DragPicture: View {
    let entries: [CatalogEntry]
    private static let iconSide: CGFloat = 28

    var body: some View {
        HStack(spacing: 8) {
            // Several items are a small pile with the first one on the top.
            ZStack(alignment: .topLeading) {
                ForEach(Array(entries.prefix(2).enumerated().reversed()), id: \.element.id) { index, entry in
                    ItemIconView(icon: ItemIcon(entry), side: Self.iconSide)
                        // Two sheets have the same color.
                        .shadow(color: .black.opacity(entries.count > 1 ? 0.5 : 0), radius: 1.5)
                        .padding([.top, .leading], CGFloat(index) * 6)
                }
            }
            if entries.count > 1 { Text(entries.count, format: .number) }
        }
        .font(Theme.Fonts.bodyEmphasized)
        .foregroundStyle(Theme.Colors.textPrimary)
        .padding(12)
        .background(Theme.Colors.control, in: RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius))
    }
}
