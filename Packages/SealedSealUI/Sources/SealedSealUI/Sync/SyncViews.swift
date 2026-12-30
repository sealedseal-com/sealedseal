import SwiftUI

/// The sync in the status bar; nothing for a vault that is not synchronized.
struct SyncStatusLabel: View {
    let sync: SyncModel
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let status = sync.status {
            // Very large text needs the whole width.
            let layout =
                typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4)) : AnyLayout(HStackLayout(spacing: 8))
            layout {
                HStack(spacing: 6) {
                    if !typeSize.isAccessibilitySize { Image(systemName: status.icon) }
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
            }
        }
    }
}

/// The part of the settings about iCloud. It is not there when nobody is signed in or the app was built without iCloud.
struct SyncSection: View {
    let sync: SyncModel
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        if sync.isUnlocked {
            if let status = sync.status {
                SettingsSection(title: .sync("Sync through iCloud")) {
                    statusView(status)
                    if !isTouch, let keeps = sync.keepsEverything { keepingSwitch(keeps) }
                    errorView
                }
            } else if let cloud = sync.cloud, cloud != .noAccount {
                SettingsSection(title: .sync("Sync through iCloud")) {
                    if cloud == .found { statusView(.otherVault) } else { offer }
                    errorView
                }
            }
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
                "When this is off and the files take more than \(limit, format: .vaultSize), those used longest ago stay only in iCloud."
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
