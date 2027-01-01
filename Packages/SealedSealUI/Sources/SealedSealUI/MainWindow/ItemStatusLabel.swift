import SealedSealCore
import SwiftUI

/// The words and the icon of a status, by the table in the plan of the sync.
struct StatusText {
    let text: LocalizedStringResource
    /// The percentage at the end of `text`, which must never be cut off.
    private(set) var part: String?
    let icon: String
    /// How much of the ring of the icon is drawn, from 0 to 1. `nil` for an icon without a share.
    var share: Double?
    /// What VoiceOver says when the text alone would not be clear.
    var spoken: LocalizedStringResource?
    /// What the help text and VoiceOver add to the text.
    private(set) var note: LocalizedStringResource?
    var isProblem = false
    /// The texts about another device, which take two lines in the list on the Mac.
    private(set) var isLong = false
    /// `nil` when nothing moves right now, also when a transfer waits or stands.
    var motion: TransferMotion?
    /// It is then the `note`, because "On device" alone does not say that the file is safe.
    let isAlsoInCloud: Bool
    /// Always offline or always online, when the vault synchronizes.
    let mode: StorageMode?
    /// The icon already says the mode, so it is not shown a second time.
    var isModeInIcon: Bool { icon == mode?.icon }
    /// What VoiceOver says for the icon before the text, because the text alone does not say the mode.
    var iconTitle: LocalizedStringResource? { isModeInIcon ? mode?.title : nil }

    /// Without sync the content that is here is only "On device", whoever keeps it: nothing in the app speaks of iCloud
    /// until the vault synchronizes.
    init(_ status: ItemStatus, isSynchronized: Bool) {
        isAlsoInCloud = isSynchronized && status.state == .onDevice
        note = isAlsoInCloud ? .mainWindow("Also in iCloud") : nil
        mode = isSynchronized && status.mode != .automatic ? status.mode : nil
        switch status.state {
        case .notUploadedYet, .uploadingElsewhere: isLong = true
        default: break
        }
        switch status.state {
        case .missing: (text, icon, isProblem) = (.mainWindow("Content is missing"), "exclamationmark.triangle", true)
        case .uploading(let percent):
            let part = Self.part(percent)
            (text, icon, self.part) = (.mainWindow("Uploading · \(part)"), "arrow.up.circle", part)
            motion = status.isMoving ? .up : nil
        case .waitingForUpload: (text, icon) = (.mainWindow("Waiting for upload"), "icloud.and.arrow.up")
        case .waitingForWiFi: (text, icon) = (.mainWindow("Waiting for Wi-Fi"), "wifi")
        case .finishing: (text, icon) = (.mainWindow("Finishing"), "checkmark.icloud")
        case .notUploadedYet:
            (text, icon) = (
                status.isKept ? Self.willDownload : .mainWindow("Not uploaded yet from another device"), "hourglass"
            )
        case .uploadingElsewhere(let percent):
            let part = Self.part(percent)
            (text, self.part) = (.mainWindow("Uploading from another device · \(part)"), part)
            icon = "arrow.up.circle.dotted"
            motion = status.isMoving ? .up : nil
            note = status.isKept ? Self.willDownload : nil
        case .downloading(let percent):
            let part = Self.part(percent)
            (text, icon, self.part) = (.mainWindow("Downloading · \(part)"), "arrow.down.circle", part)
            motion = status.isMoving ? .down : nil
        case .onDevice, .onlyOnThisDevice:
            let isPinned = status.state == .onDevice && mode == .alwaysOffline
            (text, icon) = (.mainWindow("On device"), isPinned ? StorageMode.alwaysOffline.icon : "checkmark.circle")
        case .partial(let percent):
            let part = Self.part(percent)
            (text, icon, share) = (.mainWindow("On device · \(part)"), "circle", Double(percent) / 100)
            self.part = part
            spoken = .mainWindow("\(part) of the content is on this device")
        case .inCloudOnly:
            (text, icon) = (
                .mainWindow("In iCloud only"), mode == .alwaysOnline ? StorageMode.alwaysOnline.icon : "icloud"
            )
        }
    }

    private static let willDownload = LocalizedStringResource.mainWindow(
        "Will download once the other device uploads it")

    /// Both languages write the number with a space, which must not break.
    static func part(_ percent: Int) -> String { "\(percent)\u{A0}%" }

    /// `text` without `part`, with the space at the end.
    func words(in locale: Locale) -> String {
        var text = text
        text.locale = locale
        let whole = String(localized: text)
        guard let part, whole.hasSuffix(part) else { return whole }
        return String(whole.dropLast(part.count))
    }
}

struct StatusLabel: View {
    static let iconWidth: CGFloat = 16
    static let spacing: CGFloat = 4
    let status: StatusText
    /// Whether a long text with a percentage takes two lines instead of getting smaller.
    var isOnTwoLines = false
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let label = HStack(spacing: Self.spacing) {
            StatusIcon(name: status.icon, share: status.share, motion: status.motion)
                // The icon of large text is wider and must not touch the text.
                .frame(minWidth: Self.iconWidth, maxWidth: typeSize > .large ? nil : Self.iconWidth)
                .accessibilityHidden(status.iconTitle == nil)
                .accessibilityLabel(Text(status.iconTitle ?? status.text))
            Group {
                if let part = status.part, isOnTwoLines {
                    let words = status.words(in: locale)
                    // Nothing moves while the number grows, as in `WordsWithPart`.
                    ZStack(alignment: .topLeading) {
                        Text(verbatim: words + StatusText.part(100)).hidden()
                        Text(verbatim: words + part)
                    }
                    .monospacedDigit()
                } else if let part = status.part {
                    WordsWithPart(words: status.words(in: locale), part: part)
                } else {
                    Text(status.text)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(status.spoken ?? status.text))
            if let mode = status.mode, !status.isModeInIcon {
                Image(systemName: mode.icon).imageScale(.small)
                    .accessibilityLabel(Text(mode.title)).help(Text(mode.title))
            }
        }
        .foregroundStyle(status.isProblem ? Theme.Colors.error : Theme.Colors.textSecondary)
        .accessibilityElement(children: .combine)
        if let note = status.note {
            label.help(Text(note)).accessibilityValue(Text(note))
        } else {
            label
        }
    }
}

/// A text that ends with a percentage. When there is little space, only the words get smaller or are cut off. The space
/// for the number is always that of the longest one, so that nothing moves while it grows.
struct WordsWithPart: View {
    let words: String
    let part: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let isLarge = typeSize.isAccessibilitySize
        let layout =
            isLarge
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 0))
        layout {
            Text(verbatim: words).lineLimit(1).minimumScaleFactor(isLarge ? 0.5 : 0.7)
            ZStack(alignment: .leading) {
                Text(verbatim: StatusText.part(100)).hidden()
                Text(verbatim: part)
            }
            .monospacedDigit().lineLimit(1).fixedSize().layoutPriority(1)
        }
    }
}

/// The status of an item in the list or in the grid. Asks for it only while it is on the screen.
struct ItemStatusLabel: View {
    let model: VaultBrowser
    let id: FileID
    var isOnTwoLines = false

    var body: some View {
        Group {
            if let status = model.statuses[id] {
                StatusLabel(
                    status: StatusText(status, isSynchronized: model.isSynchronized), isOnTwoLines: isOnTwoLines)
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
        case .uploading, .waitingForUpload, .waitingForWiFi, .finishing, .downloading: isFolder
        case .missing, .onlyOnThisDevice, .notUploadedYet, .uploadingElsewhere, .inCloudOnly: false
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

    func marks(of mode: StorageMode) -> [Binding<Bool>] {
        let isUsed = choice.modes.contains(mode)
        let values = isUsed && choice.mode == nil ? [true, false] : [isUsed]
        // Choosing the mode again never undoes it: a folder gives it to everything in it again. The mixed state calls this
        // twice, which changes nothing more.
        return values.map { value in Binding(get: { value }, set: { _ in onChange(mode) }) }
    }
}
