import SwiftUI

/// What only the user can decide about a vault that iCloud does not have any more or that belongs to another account.
enum SyncDecision: Equatable {
    case uploadAgain, keepOnDevice
    /// `incompleteFiles` as in `VaultService.incompleteFileCount`.
    case useAccount(incompleteFiles: Int)

    var title: LocalizedStringResource {
        switch self {
        case .uploadAgain: .sync("Upload the vault to iCloud again?")
        case .keepOnDevice: .sync("Keep the vault only on this device?")
        case .useAccount: .sync("Upload the vault to this account?")
        }
    }

    /// The sentences about the consequences.
    var message: [LocalizedStringResource] {
        switch self {
        case .uploadAgain:
            [
                .sync("The vault will be in your iCloud again, encrypted, with everything that is on this device."),
                .sync("Your other devices with the vault will add what they have. Nothing is deleted on this device."),
            ]
        case .keepOnDevice:
            [
                .sync("This device will stop synchronizing the vault and its files will have no copy in iCloud."),
                .sync("If you lose this device, you lose them too."),
                .sync("Nothing is deleted. You can turn the sync on again later."),
            ]
        case .useAccount:
            [
                .sync("The vault will be uploaded from this device to the iCloud account that is signed in now."),
                .sync(
                    "The vault in the original account stays there and will no longer be synchronized with this device."
                ),
            ]
        }
    }

    /// What may be lost; empty when nothing.
    var warning: [LocalizedStringResource] {
        guard case .useAccount(let count) = self, count > 0 else { return [] }
        return [
            .sync("\(count) files are not complete on this device, so their content will be missing."),
            .sync("To keep it, sign in to the original account and download everything first."),
        ]
    }

    /// Both, as two paragraphs.
    fileprivate var text: String {
        [message, warning].filter { !$0.isEmpty }.map { sentences in
            sentences.map { String(localized: $0) }.joined(separator: " ")
        }.joined(separator: "\n\n")
    }

    var action: LocalizedStringResource {
        switch self {
        case .uploadAgain: .sync("Upload Again")
        case .keepOnDevice: .sync("Keep Only on This Device")
        case .useAccount: .sync("Use This Account")
        }
    }
}

extension View {
    func confirmsDecisions(of sync: SyncModel) -> some View { modifier(DecisionAlert(sync: sync)) }
}

private struct DecisionAlert: ViewModifier {
    @Bindable var sync: SyncModel

    func body(content: Content) -> some View {
        content.alert(
            Text(sync.decision?.title ?? .common("OK")),
            isPresented: Binding(get: { sync.decision != nil }, set: { if !$0 { sync.decision = nil } }),
            presenting: sync.decision
        ) { decision in
            Button(decision.action) { Task { await sync.confirm(decision) } }
            // Return must not upload or give up anything.
            Button(.common("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { decision in
            Text(verbatim: decision.text)
        }
    }
}

/// The files whose content is missing: their number, and their names when the user asks.
struct MissingFilesView: View {
    /// More names scroll.
    private static let shownCount = 6

    let files: [String]
    @State var isExpanded = false
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        Label {
            Text(
                .sync(
                    "The content of \(files.count) files is not in iCloud or complete on this device. Another device may still have it."
                ))
        } icon: {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.Colors.accent)
        }
        Button {
            isExpanded.toggle()
        } label: {
            Text(isExpanded ? .sync("Hide Files") : .sync("Show Files"))
                .frame(minHeight: isTouch ? Theme.Metrics.controlHeight : nil)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.Colors.accent)
        if isExpanded {
            if files.count <= Self.shownCount {
                VStack(alignment: .leading, spacing: 6) { names }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) { names }
                }
                .frame(height: 160)
            }
        }
    }

    private var names: some View {
        ForEach(files.indices, id: \.self) { index in
            Text(verbatim: files[index]).font(Theme.Fonts.caption).lineLimit(1).truncationMode(.middle)
        }
    }
}
