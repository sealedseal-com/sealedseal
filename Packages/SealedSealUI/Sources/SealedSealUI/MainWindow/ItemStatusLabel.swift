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

    /// Without sync the content that is here is only "On device", whoever keeps it: nothing in the app speaks of iCloud
    /// until the vault synchronizes.
    init(_ status: ItemStatus, isSynchronized: Bool) {
        isAlsoInCloud = isSynchronized && status.state == .onDevice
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
        case .onDevice where isSynchronized && status.pin != .none:
            (text, icon) = (.mainWindow("Pinned on device"), "pin.fill")
        case .onDevice, .onlyOnThisDevice: (text, icon) = (.mainWindow("On device"), "checkmark.circle")
        case .partial(let percent):
            let part = Self.part(percent)
            (text, icon, share) = (.mainWindow("On device · \(part)"), "circle", Double(percent) / 100)
            spoken = .mainWindow("\(part) of the content is on this device")
        case .inCloudOnly: (text, icon) = (.mainWindow("In iCloud only"), "icloud")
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
                .frame(width: 16).accessibilityHidden(true)
            Text(status.text).monospacedDigit()
        }
        .foregroundStyle(status.isProblem ? Theme.Colors.error : Theme.Colors.textSecondary)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(status.spoken ?? status.text))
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

extension ItemState {
    /// At least a part, and iCloud has everything.
    fileprivate var isHere: Bool {
        switch self {
        case .onDevice, .partial: true
        default: false
        }
    }
}

/// The switch Keep on This Device for some items.
struct KeepSwitch: Equatable {
    /// Why the switch cannot be changed.
    enum Lock: Equatable {
        case folder(name: String)
        case everything

        var reason: LocalizedStringResource {
            switch self {
            case .folder(let name): .mainWindow("Kept on this device by the folder “\(name)”.")
            case .everything: .mainWindow("Everything is kept on this device.")
            }
        }
    }

    /// All the items are kept.
    let isOn: Bool
    var lock: Lock?
    /// They are files that are here only because they were opened recently.
    var canRemove = false
}

extension KeepSwitch {
    /// `nil` without items or while the name of the folder that keeps them is not known.
    init?(_ items: [(kind: EntryKind, status: ItemStatus)], folderName: (FileID) -> String?) {
        guard !items.isEmpty else { return nil }
        isOn = items.allSatisfy { $0.status.pin != .none }
        canRemove = items.allSatisfy { kind, status in
            kind != .folder && status.pin == .none && status.state.isHere
        }
        for item in items {
            switch item.status.pin {
            case .none, .own: continue
            case .everything: lock = .everything
            case .byFolder(let folder):
                guard let name = folderName(folder) else { return nil }
                lock = .folder(name: name)
            }
            return
        }
    }
}

/// The switch as items of a menu.
struct KeepSwitchItems: View {
    let keepSwitch: KeepSwitch
    let onChange: (Bool) -> Void

    var body: some View {
        Toggle(isOn: Binding(get: { keepSwitch.isOn }, set: onChange)) {
            Text(.mainWindow("Keep on This Device"))
        }
        .disabled(keepSwitch.lock != nil)
        if let lock = keepSwitch.lock { Text(lock.reason) }
        if keepSwitch.canRemove {
            Button(.mainWindow("Remove from This Device")) { onChange(false) }
        }
    }
}
