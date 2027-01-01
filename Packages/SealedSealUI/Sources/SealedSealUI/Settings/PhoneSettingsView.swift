import SwiftUI

/// The settings on iPhone and iPad. They take the place of the main window and exist only while the vault is unlocked.
struct PhoneSettingsView: View {
    let model: AppModel
    @Environment(BackgroundLock.self) private var backgroundLock: BackgroundLock?
    @Environment(\.openURL) private var openURL

    var body: some View {
        KeySettingsScreen(model: model) { overview }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    model.closeSettings()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left").accessibilityHidden(true)
                        Text(.mainWindow("Vault"))
                    }
                    .frame(minHeight: Theme.Metrics.controlHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.Colors.accent)
                .keyboardShortcut(.cancelAction)
                Text(.settings("Settings")).font(Theme.Fonts.title).lineLimit(1).minimumScaleFactor(0.5)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Theme.Colors.border.frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if let backgroundLock { LockingSection(backgroundLock: backgroundLock, autoLock: model.autoLock) }
                    BiometricSection(keys: model.keys)
                    SettingsSection(title: .settings("Password and recovery key")) {
                        KeySettingsActions(keys: model.keys, sync: model.sync)
                    }
                    SyncSection(sync: model.sync)
                    languageSection
                    AboutSection(info: AboutInfo(value: Bundle.main.object(forInfoDictionaryKey:)))
                }
                .task(id: model.syncSettingsID) { await model.sync.refresh() }
                .frame(maxWidth: 440, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .font(Theme.Fonts.body)
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.background)
        // The gesture for going back in VoiceOver.
        .accessibilityAction(.escape) { model.closeSettings() }
    }

    private var languageSection: some View {
        SettingsSection(title: .settings("Language")) {
            SettingsNote(
                text: .settings(
                    "The app uses the language of the system. If the device has more languages, choose another one in the Settings app."
                ))
            if let url = Self.systemSettings {
                Button {
                    openURL(url)
                } label: {
                    Text(.settings("Open the Settings App")).frame(maxWidth: .infinity)
                }
                .buttonStyle(.themeSecondary)
            }
        }
    }

    /// The page of this app in the settings of the system.
    private static var systemSettings: URL? {
        #if os(iOS)
        URL(string: UIApplication.openSettingsURLString)
        #else
        // Only for the pictures in tests.
        URL(string: "app-settings:")
        #endif
    }
}

private struct LockingSection: View {
    @Bindable var backgroundLock: BackgroundLock
    let autoLock: AutoLock?

    var body: some View {
        SettingsSection(title: .settings("Locking")) {
            MinutesPicker(
                title: .settings("Lock after leaving the app"), choices: BackgroundLock.choices,
                minutes: $backgroundLock.minutes)
            SettingsNote(
                text: .settings(
                    "The content is hidden at once. Locking the device locks the vault without waiting, if the system tells the app."
                ))
            if let autoLock {
                @Bindable var autoLock = autoLock
                MinutesPicker(
                    title: .settings("Lock after inactivity"), choices: AutoLock.choices, minutes: $autoLock.minutes)
            }
        }
    }
}

private struct MinutesPicker: View {
    let title: LocalizedStringResource
    let choices: [Int]
    @Binding var minutes: Int

    var body: some View {
        // The label of a menu would not be shown outside of a form.
        Text(title).accessibilityHidden(true)
        Picker(selection: $minutes) {
            ForEach(choices, id: \.self) { minutes in
                if minutes == 0 {
                    Text(.settings("Immediately"))
                } else {
                    Text(Duration.seconds(minutes * 60), format: .units(allowed: [.minutes], width: .wide))
                }
            }
        } label: {
            Text(title)
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .frame(minHeight: Theme.Metrics.controlHeight)
    }
}
