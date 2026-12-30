import SealedSealCore
import SwiftUI

/// The words and the icon of a status, by the table in the plan of the sync.
struct StatusText {
    let text: LocalizedStringResource
    let icon: String
    /// How much of the ring of the icon is drawn, from 0 to 1. `nil` for an icon without a share.
    var share: Double?
    /// What VoiceOver says when the text alone would not be clear.
    var spoken: LocalizedStringResource?
    var isProblem = false
    /// The help text and VoiceOver add it, because "On device" alone does not say that the file is safe.
    let isAlsoInCloud: Bool
    /// Always offline or always online, when the vault synchronizes.
    let mode: StorageMode?
    /// The icon already says the mode, so it is not shown a second time.
    var isModeInIcon: Bool { icon == mode?.icon }

    /// Without sync the content that is here is only "On device", whoever keeps it: nothing in the app speaks of iCloud
    /// until the vault synchronizes.
    init(_ status: ItemStatus, isSynchronized: Bool) {
        isAlsoInCloud = isSynchronized && status.state == .onDevice
        mode = isSynchronized && status.mode != .automatic ? status.mode : nil
        switch status.state {
        case .missing: (text, icon, isProblem) = (.mainWindow("Content is missing"), "exclamationmark.triangle", true)
        case .uploading(let percent):
            let part = Self.part(percent)
            (text, icon) = (.mainWindow("Uploading · \(part)"), "arrow.up.circle")
        case .waitingForUpload: (text, icon) = (.mainWindow("Waiting for upload"), "icloud.and.arrow.up")
        case .notUploadedYet: (text, icon) = (.mainWindow("Not uploaded yet from another device"), "hourglass")
        case .downloading(let percent):
            let part = Self.part(percent)
            (text, icon) = (.mainWindow("Downloading · \(part)"), "arrow.down.circle")
        case .onDevice where mode == .alwaysOffline:
            (text, icon) = (.mainWindow("Pinned on device"), StorageMode.alwaysOffline.icon)
        case .onDevice, .onlyOnThisDevice: (text, icon) = (.mainWindow("On device"), "checkmark.circle")
        case .partial(let percent):
            let part = Self.part(percent)
            (text, icon, share) = (.mainWindow("On device · \(part)"), "circle", Double(percent) / 100)
            spoken = .mainWindow("\(part) of the content is on this device")
        case .inCloudOnly:
            (text, icon) = (
                .mainWindow("In iCloud only"), mode == .alwaysOnline ? StorageMode.alwaysOnline.icon : "icloud"
            )
        }
    }

    /// Both languages write the number with a space, which must not break.
    private static func part(_ percent: Int) -> String { "\(percent)\u{A0}%" }
}

struct StatusLabel: View {
    let status: StatusText

    var body: some View {
        let label = HStack(spacing: 6) {
            Image(systemName: status.icon, variableValue: status.share).symbolVariableValueMode(.draw)
                .frame(width: 16)
                .accessibilityHidden(!status.isModeInIcon)
                .accessibilityLabel(Text(status.mode?.title ?? status.text))
            Text(status.text).monospacedDigit().accessibilityLabel(Text(status.spoken ?? status.text))
            if let mode = status.mode, !status.isModeInIcon {
                Image(systemName: mode.icon).imageScale(.small)
                    .accessibilityLabel(Text(mode.title)).help(Text(mode.title))
            }
        }
        .foregroundStyle(status.isProblem ? Theme.Colors.error : Theme.Colors.textSecondary)
        .accessibilityElement(children: .combine)
        if status.isAlsoInCloud {
            label.help(Text(.mainWindow("Also in iCloud"))).accessibilityValue(Text(.mainWindow("Also in iCloud")))
        } else {
            label
        }
    }
}

/// The status of an item in the list or in the grid. Asks for it only while it is on the screen.
struct ItemStatusLabel: View {
    let model: VaultBrowser
    let id: FileID

    var body: some View {
        Group {
            if let status = model.statuses[id] {
                StatusLabel(status: StatusText(status, isSynchronized: model.isSynchronized))
            } else {
                Text(verbatim: " ")
            }
        }
        .onAppear { model.rowAppeared(id) }
        .onDisappear { model.rowDisappeared(id) }
        .task(id: model.revision) { await model.loadStatus(of: id) }
    }
}

extension StorageMode {
    var title: LocalizedStringResource {
        switch self {
        case .automatic: .mainWindow("Automatic")
        case .alwaysOffline: .mainWindow("Always Offline")
        case .alwaysOnline: .mainWindow("Always Online")
        }
    }

    var icon: String {
        switch self {
        case .automatic: "pin"
        case .alwaysOffline: "pin.fill"
        case .alwaysOnline: "icloud.fill"
        }
    }
}

/// The choice of the mode for some items.
struct ModeChoice: Equatable {
    /// What the user should know about the mode the items have now.
    enum Note: Equatable {
        case folder(name: String)
        case everything

        var text: LocalizedStringResource {
            switch self {
            case .folder(let name): .mainWindow("Set by the folder “\(name)”.")
            case .everything: .mainWindow("Automatic items all stay on this device.")
            }
        }
    }

    /// The modes of the items, more than one when they differ.
    let modes: Set<StorageMode>
    var note: Note?
    /// All the items are automatic and some of their content may be here.
    var canRemove = false

    /// `nil` when the items have different modes.
    var mode: StorageMode? { modes.count == 1 ? modes.first : nil }
}

extension ModeChoice {
    /// `nil` without items.
    init?(_ items: [(kind: EntryKind, status: ItemStatus)], folderName: (FileID) -> String?) {
        guard let first = items.first?.status else { return nil }
        modes = Set(items.map(\.status.mode))
        canRemove = items.allSatisfy { kind, status in
            status.mode == .automatic && !status.isKeptBySettings
                && status.state.canBeRemoved(isFolder: kind == .folder)
        }
        if case .folder(let folder) = first.source, items.allSatisfy({ $0.status.source == first.source }) {
            note = folderName(folder).map { .folder(name: $0) }
        } else if items.allSatisfy(\.status.isKeptBySettings) {
            note = .everything
        }
    }
}

extension ItemState {
    /// In a folder, the files that are safely in iCloud can be removed also while others wait.
    fileprivate func canBeRemoved(isFolder: Bool) -> Bool {
        switch self {
        case .onDevice, .partial: true
        case .uploading, .waitingForUpload, .downloading: isFolder
        case .missing, .onlyOnThisDevice, .notUploadedYet, .inCloudOnly: false
        }
    }
}

/// The choice as items of a menu.
struct ModeChoiceItems: View {
    let choice: ModeChoice
    let onChange: (StorageMode) -> Void
    let onRemove: () -> Void

    var body: some View {
        Section {
            ForEach(StorageMode.allCases, id: \.self) { mode in
                // Two different values make the system show the mixed state.
                Toggle(sources: marks(of: mode), isOn: \.self) { Text(mode.title) }
            }
            if let note = choice.note { Text(note.text) }
        } header: {
            Text(.mainWindow("Content on This Device"))
        }
        if choice.canRemove {
            Button(.mainWindow("Remove from This Device"), action: onRemove)
        }
    }

    private func marks(of mode: StorageMode) -> [Binding<Bool>] {
        let isUsed = choice.modes.contains(mode)
        let values = isUsed && choice.mode == nil ? [true, false] : [isUsed]
        // Choosing a mode is never undone by choosing it again, and doing it twice changes nothing.
        return values.map { value in Binding(get: { value }, set: { _ in onChange(mode) }) }
    }
}
