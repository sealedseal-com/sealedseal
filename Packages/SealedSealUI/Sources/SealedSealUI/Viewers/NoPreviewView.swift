import SealedSealCore
import SwiftUI

/// An open file that is only stored: what is known about it and how to get it out. Never QuickLook, which keeps
/// readable previews on the disk.
struct NoPreviewView: View {
    let entry: CatalogEntry
    /// `nil` on the Mac, where files are exported.
    @Environment(ShareOut.self) private var shareOut: ShareOut?
    @State private var anchor = ShareAnchor()

    private let dateFormat = Date.FormatStyle.dateTime.day().month().year()
    private var size: Int64 { entry.layout?.plaintextLength ?? 0 }
    private var fileExtension: String { (entry.name as NSString).pathExtension.uppercased() }

    var body: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var content: some View {
        VStack(spacing: 24) {
            VStack(spacing: 12) {
                Image(systemName: entry.icon).font(.system(size: 56, weight: .light))
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .accessibilityHidden(true)
                Text(verbatim: entry.name).font(Theme.Fonts.title).lineLimit(3).truncationMode(.middle)
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 20, verticalSpacing: 8) {
                row(.viewers("Type")) {
                    HStack(spacing: 6) {
                        Text(entry.typeTitle)
                        if !fileExtension.isEmpty { Text(verbatim: "(\(fileExtension))").lineLimit(1) }
                    }
                }
                row(.viewers("Size")) { Text(size, format: .vaultSize) }
                if let date = entry.originalDate {
                    row(.viewers("Original Date")) { Text(date, format: dateFormat) }
                }
                row(.viewers("Added")) { Text(entry.createdAt, format: dateFormat) }
            }
            VStack(spacing: 4) {
                Text(.viewers("Files of this type have no preview."))
                if shareOut == nil {
                    Text(
                        .viewers(
                            "To open the file in another app, choose Export… in its menu in the list or drag it out of the window."
                        ))
                } else {
                    Text(.viewers("Share the file to open it in another app."))
                }
            }
            .foregroundStyle(Theme.Colors.textSecondary)
            if let shareOut {
                Button(.mainWindow("Share…")) { shareOut.ask([entry], from: anchor) }
                    .buttonStyle(.themePrimary)
                    .shareAnchor(anchor)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 480)
        .padding(24)
    }

    private func row(_ title: LocalizedStringResource, @ViewBuilder value: () -> some View) -> some View {
        GridRow {
            Text(title).foregroundStyle(Theme.Colors.textSecondary).gridColumnAlignment(.trailing)
            value().gridColumnAlignment(.leading)
        }
        .accessibilityElement(children: .combine)
    }
}
