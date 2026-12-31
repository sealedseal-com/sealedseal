import SealedSealCore
import SwiftUI

/// The thumbnail of a file in a row or a tile. The icon of its type until it is loaded, and when there is none.
struct ItemPicture: View {
    let model: VaultBrowser
    let entry: CatalogEntry
    let size: Thumbnails.Size
    /// Held only while it is on the screen: a lazy stack keeps the state of every row that was ever shown.
    @State private var image: CGImage?
    @Environment(\.isTouch) private var isTouch

    /// The side of the square in a row.
    static func rowSide(isTouch: Bool) -> CGFloat { isTouch ? 36 : 28 }

    var body: some View {
        // The container stays the same when the content changes, so it does not disappear and load again.
        ZStack {
            if let image = image ?? model.thumbnails.cached(entry.id, size) {
                switch size {
                case .row: row(image)
                case .tile: tile(image)
                }
            } else {
                icon.foregroundStyle(Theme.Colors.textSecondary)
            }
        }
        // On iPhone and iPad a narrow icon starts at the same edge as everything above and under it.
        .frame(
            width: size == .row ? Self.rowSide(isTouch: isTouch) : nil,
            height: size == .row ? Self.rowSide(isTouch: isTouch) : 96,
            alignment: size == .row && isTouch ? .leading : .center
        )
        .accessibilityHidden(true)
        .task(id: [model.revision, model.thumbnailVersion]) {
            guard image == nil else { return }
            let loaded = await model.thumbnail(of: entry, size)
            if !Task.isCancelled { image = loaded }
        }
        .onDisappear { image = nil }
    }

    @ViewBuilder private var icon: some View {
        let symbol = Image(systemName: entry.icon)
        switch size {
        // Symbols have different proportions, so the longer side of each one is that of a thumbnail.
        case .row: symbol.resizable().scaledToFit().fontWeight(.light)
        case .tile: symbol.font(.system(size: 34, weight: .light))
        }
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
private struct VideoMark: View {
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

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: entries.count == 1 ? entries[0].icon : "doc.on.doc")
            if entries.count > 1 { Text(entries.count, format: .number) }
        }
        .font(Theme.Fonts.bodyEmphasized)
        .foregroundStyle(Theme.Colors.textPrimary)
        .padding(12)
        .background(Theme.Colors.control, in: RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius))
    }
}
