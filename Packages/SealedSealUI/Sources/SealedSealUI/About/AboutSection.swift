import SwiftUI

/// The last section of the settings on iPhone and iPad. The Mac has the About window.
struct AboutSection: View {
    static let title: LocalizedStringResource = .about("About")
    static let versionTitle: LocalizedStringResource = .about("Version")

    let info: AboutInfo

    var body: some View {
        SettingsSection(title: Self.title) {
            HStack(spacing: 12) {
                Text(Self.versionTitle)
                Spacer(minLength: 0)
                Text(verbatim: info.version).foregroundStyle(Theme.Colors.textSecondary)
            }
            .accessibilityElement(children: .combine)
            // Opens the browser; the app itself asks for nothing. VoiceOver announces a link.
            Link(destination: AboutInfo.website) {
                Text(verbatim: AboutInfo.websiteName)
                    .frame(maxWidth: .infinity, minHeight: Theme.Metrics.controlHeight, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .foregroundStyle(Theme.Colors.accent)
        }
    }
}
