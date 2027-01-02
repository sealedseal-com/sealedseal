import SealedSealCore
import SwiftUI

/// The date of an item in the list: of the file, in the trash of the deletion, which only VoiceOver has to be told.
struct ItemDate: View {
    let date: Date
    let isDeletion: Bool
    @Environment(\.locale) private var locale

    var body: some View {
        let short = CatalogEntry.shortDate(date, in: locale)
        let text = Text(verbatim: short)
            .foregroundStyle(Theme.Colors.textSecondary)
            .accessibilityLabel(isDeletion ? Text(.mainWindow("Deleted on \(short)")) : Text(verbatim: short))
        #if os(macOS)
        text.help(Text(verbatim: CatalogEntry.fullDate(date, in: locale)))
        #else
        // There is no pointer, and VoiceOver would read the help after the date.
        text
        #endif
    }
}

/// The date in a row of iPhone and iPad, for `DetailsRow`. Nothing for a folder.
struct ItemRowDate: View {
    let model: VaultBrowser
    let entry: CatalogEntry
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // The details of very large text are under each other, and the row must not get another line.
        if !typeSize.isAccessibilitySize, entry.kind != .folder, let date = model.listDate(of: entry) {
            ViewThatFits(in: .horizontal) {
                ItemDate(date: date, isDeletion: model.location == .trash).lineLimit(1)
                // Without any space the date is not there at all, also for VoiceOver.
                Color.clear.frame(width: 0, height: 0)
            }
            .layoutValue(key: DetailsRow.GivesWay.self, value: true)
        }
    }
}

/// The details of an item next to each other. The one that gives way is there only when all of them fit whole; without
/// it the others are in an ordinary `HStack`.
struct DetailsRow: Layout {
    struct GivesWay: LayoutValueKey { static let defaultValue = false }

    private let rest = AnyLayout(HStackLayout(spacing: ListMetrics.detailsSpacing))

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        if let size = sizeOfAll(subviews, in: proposal.width) { return size }
        let others = withoutDate(subviews)
        var restCache = rest.makeCache(subviews: others)
        return rest.sizeThatFits(proposal: proposal, subviews: others, cache: &restCache)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        if sizeOfAll(subviews, in: proposal.width) != nil {
            var left = bounds.minX
            for subview in subviews {
                subview.place(at: CGPoint(x: left, y: bounds.midY), anchor: .leading, proposal: .unspecified)
                left += subview.sizeThatFits(.unspecified).width + ListMetrics.detailsSpacing
            }
            return
        }
        for subview in subviews where subview[GivesWay.self] { subview.place(at: bounds.origin, proposal: .zero) }
        let others = withoutDate(subviews)
        var restCache = rest.makeCache(subviews: others)
        rest.placeSubviews(in: bounds, proposal: proposal, subviews: others, cache: &restCache)
    }

    /// The size of all of them, or `nil` when none gives way or they do not fit.
    private func sizeOfAll(_ subviews: Subviews, in width: CGFloat?) -> CGSize? {
        guard subviews.contains(where: { $0[GivesWay.self] }) else { return nil }
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let needed = sizes.map(\.width).reduce(0, +) + ListMetrics.detailsSpacing * CGFloat(sizes.count - 1)
        guard needed <= width ?? .infinity else { return nil }
        return CGSize(width: needed, height: sizes.map(\.height).max() ?? 0)
    }

    private func withoutDate(_ subviews: Subviews) -> Subviews {
        subviews[subviews.indices.filter { !subviews[$0][GivesWay.self] }]
    }
}

extension VaultBrowser {
    /// The date in the list, in the trash that of the deletion; `nil` when it is not known.
    func listDate(of entry: CatalogEntry) -> Date? { location == .trash ? entry.trashedAt : entry.shownDate }
}

extension CatalogEntry {
    static func shortDate(_ date: Date, in locale: Locale) -> String {
        date.formatted(.dateTime.day().month().year().locale(locale))
    }

    static func fullDate(_ date: Date, in locale: Locale) -> String {
        date.formatted(Date.FormatStyle(date: .long, time: .shortened).locale(locale))
    }
}
