#if os(macOS)
import SwiftUI

/// What the About window says about the app. The version is one whole number, so the build number is left out.
struct AboutInfo: Equatable {
    let name: String
    let version: String
    let copyright: String

    init(name: String, version: String, copyright: String) {
        self.name = name
        self.version = version
        self.copyright = copyright
    }

    /// `value` returns the value of a key of `Info.plist`.
    init(value: (String) -> Any?) {
        func text(_ key: String) -> String { value(key) as? String ?? "" }
        self.init(
            name: text("CFBundleName"), version: text("CFBundleShortVersionString"),
            copyright: text("NSHumanReadableCopyright"))
    }

    var versionText: LocalizedStringResource { .about("Version \(version)") }
}

struct AboutView: View {
    let info: AboutInfo
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 6) {
            // The app icon without its background, which is the color of the window, so there is no edge to see.
            Image("LockSeal", bundle: .module).resizable().frame(width: 120, height: 120)
                .accessibilityHidden(true)
                .padding(.bottom, 12)
            Text(verbatim: info.name).font(Theme.Fonts.title).foregroundStyle(Theme.Colors.textPrimary)
            Text(info.versionText).font(Theme.Fonts.body).foregroundStyle(Theme.Colors.textPrimary)
            Text(verbatim: info.copyright).font(Theme.Fonts.caption).foregroundStyle(Theme.Colors.textSecondary)
                .padding(.top, 8)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 32)
        .padding(.vertical, 36)
        .frame(width: 300)
        .background(Theme.Colors.iconBackground)
        // One element, so that the escape gesture works wherever VoiceOver is in the window.
        .accessibilityElement(children: .combine)
        .accessibilityAction(.escape, onClose)
    }
}
#endif
