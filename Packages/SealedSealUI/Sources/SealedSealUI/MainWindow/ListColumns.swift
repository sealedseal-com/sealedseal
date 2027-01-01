#if os(macOS)
import AppKit
import SealedSealCore
import SwiftUI

/// The columns of the list on the Mac. Name, size and status are always there; the type and then the date only when they
/// leave enough space for the names. One value for the whole list, so all rows change at once.
struct ListColumns: Equatable {
    /// For the text of a name, without the picture and the mark of the selecting.
    static let nameWidth: CGFloat = 220
    /// The space for the mark is kept also without the selecting, so that Select never changes the columns.
    static let markWidth: CGFloat = 28
    static let pictureSpacing: CGFloat = 10
    static let typeWidth: CGFloat = 80
    /// For the number of items in a folder with thousands of them.
    static let sizeWidth: CGFloat = 84
    static let spacing: CGFloat = 10
    /// On each side of a row.
    static let padding: CGFloat = 12
    /// A hidden column returns only with so much more space than it needs. Otherwise the list would jump while the window
    /// is resized slowly around the limit.
    static let reserve: CGFloat = 24

    private(set) var hasType = false
    private(set) var hasDate = false

    /// - Parameter width: Of a whole row.
    @MainActor mutating func adapt(to width: CGFloat, texts: ListTextWidths) {
        func fits(_ needed: CGFloat, _ isShown: Bool) -> Bool { width >= needed + (isShown ? 0 : Self.reserve) }
        let withType = Self.needed(texts) + Self.spacing + Self.typeWidth
        hasType = fits(withType, hasType)
        hasDate = hasType && fits(withType + Self.spacing + texts.date, hasDate)
    }

    /// The width of a row with only the columns that are always there.
    @MainActor static func needed(_ texts: ListTextWidths) -> CGFloat {
        let name = nameWidth + ItemPicture.rowSide(isTouch: false) + pictureSpacing + markWidth
        return 2 * padding + name + spacing + sizeWidth + spacing + texts.status
    }
}

/// The widths of the columns whose texts depend on the language.
@MainActor struct ListTextWidths {
    let status: CGFloat
    let date: CGFloat

    private static var known: [Locale: ListTextWidths] = [:]

    static func of(_ locale: Locale) -> ListTextWidths {
        if let widths = known[locale] { return widths }
        let widths = ListTextWidths(locale)
        known[locale] = widths
        return widths
    }

    private init(_ locale: Locale) {
        status = Self.statuses.map { Self.width(of: $0, in: locale) }.max() ?? 0
        // The names of the months have different lengths; two digits are the longest day.
        let months = (0..<12).map { Date(timeIntervalSince1970: (27 + 30.4 * Double($0)) * 86_400) }
        date = (months.map { Self.width(CatalogEntry.shortDate($0, in: locale)) }.max() ?? 0).rounded(.up) + 1
    }

    /// Every status the list can show, with the longest percentage.
    static let statuses: [StatusText] = {
        let states: [ItemState] = [
            .missing, .uploading(percent: 100), .waitingForUpload, .waitingForWiFi, .finishing, .onlyOnThisDevice,
            .notUploadedYet, .uploadingElsewhere(percent: 100), .downloading(percent: 100), .onDevice,
            .partial(percent: 100), .inCloudOnly,
        ]
        return states.flatMap { state in
            StorageMode.allCases.map { StatusText(ItemStatus(state: state, mode: $0), isSynchronized: true) }
        }
    }()

    /// Of the whole label. Only the long texts about another device are on two lines.
    private static func width(of status: StatusText, in locale: Locale) -> CGFloat {
        let text = status.words(in: locale) + (status.part ?? "")
        var width = StatusLabel.iconWidth + StatusLabel.spacing
        width += status.isLong ? widthOnTwoLines(text) : Self.width(text)
        if let mode = status.mode, !status.isModeInIcon { width += StatusLabel.spacing + iconWidth(mode.icon) }
        // The system may round each part up.
        return width.rounded(.up) + 1
    }

    private static func widthOnTwoLines(_ text: String) -> CGFloat {
        // Not at the space before the percent sign, which does not break.
        let words = text.split(separator: " ")
        return (1..<max(words.count, 2)).map { count in
            max(width(words.prefix(count).joined(separator: " ")), width(words.dropFirst(count).joined(separator: " ")))
        }.min() ?? 0
    }

    private static func width(_ text: String) -> CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: Theme.Fonts.bodySize, weight: .regular)
        return NSAttributedString(string: text, attributes: [.font: font]).size().width
    }

    private static func iconWidth(_ name: String) -> CGFloat {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: Theme.Fonts.bodySize, weight: .regular, scale: .small))?
            .size.width ?? 0
    }
}

/// The places of the columns, the same in the heading and in the rows.
private struct ColumnsLayout<Name: View, Kind: View, Day: View, Size: View, Status: View>: View {
    let columns: ListColumns
    @ViewBuilder let name: Name
    @ViewBuilder let kind: Kind
    @ViewBuilder let day: Day
    @ViewBuilder let size: Size
    @ViewBuilder let status: Status
    @Environment(\.locale) private var locale

    var body: some View {
        let texts = ListTextWidths.of(locale)
        HStack(spacing: ListColumns.spacing) {
            name.frame(maxWidth: .infinity, alignment: .leading)
            if columns.hasType { kind.frame(width: ListColumns.typeWidth, alignment: .leading) }
            if columns.hasDate { day.frame(width: texts.date, alignment: .leading) }
            size.minimumScaleFactor(0.8).frame(width: ListColumns.sizeWidth, alignment: .trailing)
            status.lineLimit(2).frame(width: texts.status, alignment: .leading)
        }
        .lineLimit(1)
        .padding(.horizontal, ListColumns.padding)
    }
}

struct ListHeading: View {
    let model: VaultBrowser
    let columns: ListColumns

    var body: some View {
        ColumnsLayout(columns: columns) {
            SortHeading(model: model, criterion: .name)
        } kind: {
            SortHeading(model: model, criterion: .type)
        } day: {
            SortHeading(model: model, criterion: .date)
        } size: {
            SortHeading(model: model, criterion: .size)
        } status: {
            Text(.mainWindow("Status")).accessibilityHidden(true)
        }
        .font(Theme.Fonts.sectionHeading)
        .tracking(Theme.Fonts.sectionHeadingTracking)
        .textCase(.uppercase)
        .foregroundStyle(Theme.Colors.textSecondary)
        .padding(.vertical, 10)
    }
}

/// The content of a row with columns.
struct ItemColumns: View {
    let model: VaultBrowser
    let entry: CatalogEntry
    let isSelected: Bool
    let columns: ListColumns

    var body: some View {
        ColumnsLayout(columns: columns) {
            HStack(spacing: ListColumns.pictureSpacing) {
                if model.isSelecting { SelectionMark(isSelected: isSelected) }
                ItemPicture(model: model, entry: entry, size: .row)
                VStack(alignment: .leading, spacing: 0) {
                    ItemTitle(entry: entry, isSelected: isSelected)
                    ResultPlace(model: model, entry: entry)
                }
            }
        } kind: {
            Text(entry.typeTitle).foregroundStyle(Theme.Colors.textSecondary)
        } day: {
            ItemDate(date: model.listDate(of: entry), isDeletion: model.location == .trash)
        } size: {
            ItemSize(model: model, entry: entry)
        } status: {
            ItemStatusLabel(model: model, id: entry.id, isOnTwoLines: true)
        }
    }
}

/// The date of an item in its column: of the file, in the trash of the deletion, which only VoiceOver has to be told.
private struct ItemDate: View {
    let date: Date?
    let isDeletion: Bool
    @Environment(\.locale) private var locale

    var body: some View {
        if let date {
            let short = CatalogEntry.shortDate(date, in: locale)
            Text(verbatim: short)
                .foregroundStyle(Theme.Colors.textSecondary)
                .accessibilityLabel(isDeletion ? Text(.mainWindow("Deleted on \(short)")) : Text(verbatim: short))
                .help(Text(verbatim: CatalogEntry.fullDate(date, in: locale)))
        } else {
            // Without any view the column would be missing and the others would move.
            Text(verbatim: " ").accessibilityHidden(true)
        }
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
#endif
