import SwiftUI

/// The sync in the status bar; nothing for a vault that is not synchronized.
struct SyncStatusLabel: View {
    let sync: SyncModel
    /// Used only on iPhone and iPad. The Mac opens the window with the settings.
    var onSettings: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.isTouch) private var isTouch
    @Environment(\.isNarrow) private var isNarrow

    var body: some View {
        if let status = sync.status {
            // Very large text needs the whole width.
            let layout =
                typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
            layout {
                HStack(spacing: 6) {
                    if !typeSize.isAccessibilitySize {
                        StatusIcon(name: status.icon, motion: sync.motion)
                            .symbolAtEdge(margin: isNarrow ? 1 : 0, relativeTo: .footnote)
                    }
                    Text(status.title)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(status.explanation ?? status.title))
                if status.canTryAgain {
                    Button(.common("Try Again")) { Task { await sync.tryAgain() } }
                        .buttonStyle(.plain)
                        .foregroundStyle(Theme.Colors.accent)
                        .disabled(sync.isWorking)
                }
                if status.needsDecision { settingsButton.buttonStyle(.plain).foregroundStyle(Theme.Colors.accent) }
            }
        }
    }

    @ViewBuilder private var settingsButton: some View {
        if isTouch {
            if let onSettings { Button(.settings("Open Settings…"), action: onSettings) }
        } else {
            #if os(macOS)
            SettingsLink { Text(.settings("Open Settings…")) }
            #endif
        }
    }
}

/// The part of the settings about iCloud. When nobody is signed in or the app was built without iCloud, it is there only
/// for files with missing content.
struct SyncSection: View {
    let sync: SyncModel
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        if sync.isUnlocked, sync.status != nil || isOffered || !sync.missingFiles.isEmpty {
            SettingsSection(title: .sync("Sync through iCloud")) {
                if let status = sync.status {
                    statusView(status)
                    if sync.state.lacksNotifications {
                        SettingsNote(
                            text: .sync(
                                "iCloud does not announce changes to this device now. While the app is open, it asks every few seconds."
                            ))
                    }
                    missingFiles
                    decisions(status)
                    if !isTouch, let keeps = sync.keepsEverything { keepingSwitch(keeps) }
                    if isTouch, let wait = sync.largeFilesWaitForWiFi { wifiSwitch(wait) }
                } else {
                    missingFiles
                    if isOffered { if sync.cloud == .found { statusView(.otherVault) } else { offer } }
                }
                errorView
            }
            .confirmsDecisions(of: sync)
        }
    }

    /// Whether there is something to say about the sync of a vault that is only on this device.
    private var isOffered: Bool { sync.cloud.map { $0 != .noAccount } ?? false }

    @ViewBuilder private var missingFiles: some View {
        if !sync.missingFiles.isEmpty { MissingFilesView(files: sync.missingFiles.map(\.name)) }
    }

    @ViewBuilder private func decisions(_ status: VaultSyncStatus) -> some View {
        switch status {
        case .removedFromCloud:
            SettingsNote(text: .sync("Nothing is synchronized until you decide."))
            button(.sync("Upload Again…")) { sync.decision = .uploadAgain }
            button(.sync("Keep Only on This Device…")) { sync.decision = .keepOnDevice }
        case .otherAccount: button(.sync("Use This Account Instead…")) { await sync.askAboutAccount() }
        default: EmptyView()
        }
    }

    @ViewBuilder private var errorView: some View {
        if let error = sync.error { ErrorText(error.message) }
    }

    @ViewBuilder private func statusView(_ status: VaultSyncStatus) -> some View {
        Label {
            Text(status.explanation ?? status.title)
        } icon: {
            Image(systemName: status.icon).foregroundStyle(Theme.Colors.accent)
        }
        if status == .otherVault {
            SettingsNote(
                text: isTouch
                    ? .sync(
                        "To have its files on all devices, import the originals into the vault in iCloud on another device."
                    )
                    : .sync(
                        "To have its files on all devices, export them and import them into the vault in iCloud on another device."
                    ))
        }
        if status.canTryAgain { button(.common("Try Again")) { await sync.tryAgain() } }
    }

    @ViewBuilder private var offer: some View {
        SettingsNote(
            text: .sync(
                "The vault will be stored in your iCloud, encrypted, and you can open it on your other devices with its password."
            ))
        button(.sync("Turn On Sync")) { await sync.turnOn() }
    }

    @ViewBuilder private func keepingSwitch(_ keeps: Bool) -> some View {
        let limit = CacheLimit.mac
        Toggle(isOn: Binding(get: { keeps }, set: { isOn in Task { await sync.setKeepsEverything(isOn) } })) {
            Text(.sync("Keep everything on this Mac"))
        }
        .tint(Theme.Colors.accent)
        .disabled(sync.isWorking)
        SettingsNote(
            text: .sync(
                "When this is off and automatic items exceed \(limit, format: .vaultSize), those used longest ago stay only in iCloud."
            ))
    }

    @ViewBuilder private func wifiSwitch(_ wait: Bool) -> some View {
        Toggle(isOn: Binding(get: { wait }, set: { isOn in Task { await sync.setLargeFilesWaitForWiFi(isOn) } })) {
            Text(.sync("Upload large files only over Wi-Fi"))
        }
        .tint(Theme.Colors.accent)
        SettingsNote(
            text: .sync(
                "This applies to files over \(SyncState.largeFile, format: .vaultSize). Everything else is uploaded over any network."
            ))
    }

    private func button(_ title: LocalizedStringResource, action: @escaping () async -> Void) -> some View {
        Button {
            Task { await action() }
        } label: {
            Text(title).frame(maxWidth: isTouch ? .infinity : nil)
        }
        .buttonStyle(.themeSecondary)
        .disabled(sync.isWorking)
    }
}
