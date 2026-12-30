import SealedSealCore
import SwiftUI

struct SidebarView: View {
    let model: VaultBrowser
    let onPrompt: (Prompt) -> Void
    let onSettings: (() -> Void)?
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    SidebarRow(
                        isSelected: model.location == .folder(nil), action: { go(to: .folder(nil)) },
                        label: {
                            Text(.mainWindow("Vault"))
                                .font(Theme.Fonts.sectionHeading)
                                .tracking(Theme.Fonts.sectionHeadingTracking)
                                .textCase(.uppercase)
                                .foregroundStyle(Theme.Colors.textSecondary)
                        }
                    )
                    .dropsIntoFolder(nil, of: model)
                    ForEach(model.folders) { folder in row(for: folder) }
                    SidebarRow(
                        isSelected: model.location == .trash, action: { go(to: .trash) },
                        label: {
                            SidebarLabel(
                                text: Text(.mainWindow("Trash")), icon: "trash", isSelected: model.location == .trash)
                        }
                    )
                    .foregroundStyle(Theme.Colors.textSecondary)
                    .padding(.top, 8)
                }
                .padding(.vertical, 18)
            }
            .accessibilityLabel(Text(.mainWindow("Folders")))
            Theme.Colors.border.frame(height: 1)
            footer
        }
        .padding(.horizontal, 12)
        .background(Theme.Colors.sidebar)
    }

    private func row(for folder: FolderNode) -> some View {
        let isSelected = model.location == .folder(folder.id)
        return SidebarRow(
            isSelected: isSelected, action: { go(to: .folder(folder.id)) },
            label: {
                SidebarLabel(text: Text(verbatim: folder.entry.name), icon: "folder", isSelected: isSelected)
                    // Very deep folders stay readable.
                    .padding(.leading, CGFloat(min(folder.depth, 6)) * 20)
            }
        )
        #if os(macOS)
        .overlay {
            // The button stays for the keyboard and VoiceOver.
            ItemMouse { _ in
                go(to: .folder(folder.id))
            } onDrag: {
                model.startDrag(of: [folder.entry])
            }
        }
        #else
        .onDrag { VaultItemsDrag.provider(for: [folder.id]) }
        #endif
        .accessibilityValue(Text(.mainWindow("Level \(folder.depth + 1)")))
        .contextMenu { ItemMenu(model: model, entries: [folder.entry], isInTrash: false, onPrompt: onPrompt) }
        .task(id: model.revision) { await model.loadStatusForMenu(of: folder.id) }
        .dropsIntoFolder(folder.id, of: model)
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if let usage = model.shownUsage {
                VStack(spacing: 8) {
                    HStack {
                        Text(isTouch ? .mainWindow("On this device") : .mainWindow("On this Mac"))
                        Spacer()
                        Text(
                            .mainWindow(
                                "\(usage.localBytes, format: .vaultSize) of \(usage.vaultBytes, format: .vaultSize)"))
                    }
                    .font(Theme.Fonts.caption)
                    .foregroundStyle(Theme.Colors.textSecondary)
                    ThinProgressBar(value: Double(usage.localBytes) / Double(max(usage.vaultBytes, 1)), height: 4)
                }
                .accessibilityElement(children: .combine)
                // VoiceOver then does not announce every change of the number.
                .accessibilityAddTraits(.updatesFrequently)
            }
            HStack(spacing: 8) {
                Button {
                    model.lock()
                } label: {
                    Label {
                        Text(.common("Lock"))
                    } icon: {
                        Image(systemName: "lock")
                    }.frame(maxWidth: .infinity)
                }
                .buttonStyle(.themeSecondary)
                .keyboardShortcut("l")
                if let onSettings {
                    Button(action: onSettings) { HeaderIcon(name: "gearshape") }
                        .buttonStyle(.themeSecondary)
                        .keyboardShortcut(",")
                        .accessibilityLabel(Text(.settings("Settings")))
                }
            }
            .padding(.top, 6)
        }
        .padding(EdgeInsets(top: 14, leading: 8, bottom: 18, trailing: 8))
    }

    private func go(to location: VaultLocation) {
        Task { await model.go(to: location) }
    }
}

extension VaultBrowser {
    /// `nil` also for a vault without content, where "0 bytes of 0 bytes" would say nothing.
    var shownUsage: StorageUsage? { usage.flatMap { $0.vaultBytes > 0 ? $0 : nil } }
}

private struct SidebarRow<Label: View>: View {
    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let label: Label
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Metrics.smallRadius)
        Button(action: action) {
            label
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: isTouch ? 44 : 32, alignment: .leading)
                .background(isSelected ? Theme.Colors.sidebarSelection : .clear, in: shape)
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct SidebarLabel: View {
    let text: Text
    let icon: String
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(isSelected ? AnyShapeStyle(Theme.Colors.accent) : AnyShapeStyle(.foreground))
                .frame(width: 16)
                .accessibilityHidden(true)
            text.font(isSelected ? Theme.Fonts.bodyEmphasized : Theme.Fonts.body).lineLimit(1)
        }
    }
}

struct ThinProgressBar: View {
    let value: Double
    let height: CGFloat

    var body: some View {
        Capsule().fill(Theme.Colors.track)
            .overlay(alignment: .leading) {
                GeometryReader { geometry in
                    Capsule().fill(Theme.Colors.accent).frame(width: geometry.size.width * min(max(value, 0), 1))
                }
            }
            .frame(height: height)
            .accessibilityHidden(true)
    }
}
