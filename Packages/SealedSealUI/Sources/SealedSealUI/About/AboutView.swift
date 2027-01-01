import SwiftUI

/// What the app says about itself, in the About window of the Mac and in the settings of iPhone and iPad.
/// The version is one whole number, so the build number is left out.
struct AboutInfo: Equatable {
    static let websiteName = "sealedseal.com"
    /// Without parameters, so that it says nothing about the device, the version or the vault.
    static let website: URL = {
        guard let url = URL(string: "https://\(websiteName)") else { preconditionFailure("A constant address") }
        return url
    }()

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

#if os(macOS)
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
