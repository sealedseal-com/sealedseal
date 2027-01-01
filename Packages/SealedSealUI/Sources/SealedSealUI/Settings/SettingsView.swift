#if os(macOS)
import SwiftUI

/// The content of the settings window: locking, keys and language.
public struct SettingsView: View {
    private static let languageSettings = URL(
        string: "x-apple.systempreferences:com.apple.Localization-Settings.extension")

    private let model: AppModel
    @Bindable private var autoLock: AutoLock
    @Bindable private var backgroundLock: BackgroundLock
    @Environment(\.openURL) private var openURL

    public init(model: AppModel, autoLock: AutoLock, backgroundLock: BackgroundLock) {
        self.model = model
        self.autoLock = autoLock
        self.backgroundLock = backgroundLock
    }

    public var body: some View {
        content
            .frame(width: 460)
            .fixedSize(horizontal: false, vertical: true)
            .background(Theme.Colors.background)
            .modifier(PrivacyCover(model: model))
            .preferredColorScheme(.dark)
            .tint(Theme.Colors.accent)
    }

    /// While the device is sharing, the vault is locked and only a new recovery key could be here.
    @ViewBuilder private var content: some View {
        if model.sharing.isSharing, case .recoveryKey = model.keys.screen {
            SharingWarningView(model: model)
        } else {
            KeySettingsScreen(model: model) { overview }
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 28) {
            SettingsSection(title: .settings("Locking")) {
                Picker(selection: $backgroundLock.minutes) {
                    ForEach(BackgroundLock.choices, id: \.self) { MinutesText(minutes: $0) }
                } label: {
                    Text(.settings("Lock after leaving the app"))
                }
                SettingsNote(
                    text: .settings("The content is hidden at once. A running import or export is finished first."))
                Picker(selection: $autoLock.minutes) {
                    ForEach(AutoLock.choices, id: \.self) { MinutesText(minutes: $0) }
                } label: {
                    Text(.settings("Lock after inactivity"))
                }
                SettingsNote(
                    text: .settings("The vault also locks when the screen locks and when the Mac goes to sleep."))
            }
            BiometricSection(keys: model.keys)
            SettingsSection(title: .settings("Password and recovery key")) {
                KeySettingsActions(keys: model.keys, sync: model.sync)
            }
            SyncSection(sync: model.sync)
            SettingsSection(title: .settings("Language")) {
                SettingsNote(
                    text: .settings(
                        "The app uses the language of the system. You can choose another one in System Settings, under Language & Region."
                    ))
                if let url = Self.languageSettings {
                    Button(.settings("Open System Settings")) { openURL(url) }.buttonStyle(.themeSecondary)
                }
            }
        }
        .task(id: model.syncSettingsID) { await model.sync.refresh() }
        .font(Theme.Fonts.body)
        .foregroundStyle(Theme.Colors.textPrimary)
        .padding(28)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
