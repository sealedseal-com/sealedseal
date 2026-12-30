import SealedSealCore
import SwiftUI

/// The place on the screen where the sharing was started.
@MainActor final class ShareAnchor {
    #if os(iOS)
    fileprivate(set) weak var view: UIView?
    #endif
}

/// The button in the header of an open file. Without `ShareOut` in the environment, as on the Mac, there is none.
struct ShareButton: View {
    let entry: CatalogEntry
    let onShare: () -> Void
    @Environment(ShareOut.self) private var shareOut: ShareOut?
    @State private var anchor = ShareAnchor()

    var body: some View {
        if let shareOut {
            Button {
                onShare()
                shareOut.ask([entry], from: anchor)
            } label: {
                HeaderIcon(name: "square.and.arrow.up")
            }
            .buttonStyle(.themeSecondary)
            .fixedSize()
            .shareAnchor(anchor)
            .accessibilityLabel(Text(.mainWindow("Share…")))
        }
    }
}

/// Everything that sharing shows, above the main window and the viewers.
struct ShareOutPresentation: ViewModifier {
    let model: ShareOut
    @State private var window = ShareAnchor()

    private var asked: [CatalogEntry]? {
        if case .asking(let entries) = model.step { entries } else { nil }
    }

    private var sheet: ShareOut.Sheet? {
        if case .sheet(let sheet) = model.step { sheet } else { nil }
    }

    func body(content: Content) -> some View {
        presentation(content)
            #if os(iOS)
        .task(id: sheet?.id) {
            if let sheet { await ShareSheet.show(sheet, of: model, in: window) }
        }
            #endif
    }

    private func presentation(_ content: Content) -> some View {
        content
            .shareAnchor(window)
            .overlay {
                if case .preparing(let preparation) = model.step {
                    PreparationView(preparation: preparation) { model.cancelPreparation() }
                }
            }
            .alert(
                Text(.mainWindow("\(asked?.count ?? 1) files will leave the vault")),
                isPresented: Binding(get: { asked != nil }, set: { if !$0 { model.cancelAsking() } }),
                presenting: asked
            ) { entries in
                Button(.mainWindow("Share…")) { model.confirm(entries) }
                Button(.common("Cancel"), role: .cancel) { model.cancelAsking() }
            } message: { _ in
                Text(.mainWindow("The exported copy will not be encrypted. Anyone with access to it can read it."))
            }
            .alert(
                Text(.mainWindow("Something went wrong")),
                isPresented: Binding(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } }),
                presenting: model.problem
            ) { _ in
                Button(.common("OK")) { model.problem = nil }
            } message: { problem in
                Text(problem.message)
            }
    }
}

/// Not a sheet, because the share sheet could be shown only after that one is closed.
private struct PreparationView: View {
    let preparation: ShareOut.Preparation
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.6).ignoresSafeArea()
            VStack(spacing: 16) {
                VStack(spacing: 16) {
                    Text(.mainWindow("Preparing \(preparation.number) of \(preparation.total)"))
                        .font(Theme.Fonts.bodyEmphasized)
                    ThinProgressBar(value: part, height: 4)
                    if isDownloading {
                        Text(.mainWindow("Downloading the file…"))
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.Colors.textSecondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityValue(Text(part, format: .percent.precision(.fractionLength(0))))
                Button(.common("Cancel"), action: onCancel).buttonStyle(.themeSecondary)
            }
            .multilineTextAlignment(.center)
            .padding(24)
            .frame(maxWidth: 320)
            .background(Theme.Colors.background, in: RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius))
            .padding(24)
        }
        .foregroundStyle(Theme.Colors.textPrimary)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }

    private var isDownloading: Bool { if case .downloading = preparation.step { true } else { false } }

    private var part: Double {
        switch preparation.step {
        case .downloading(let part), .writing(let part): part
        }
    }
}

extension View {
    /// The share sheet can then point to this view.
    @ViewBuilder func shareAnchor(_ anchor: ShareAnchor) -> some View {
        #if os(iOS)
        background(AnchorView(anchor: anchor).accessibilityHidden(true))
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct AnchorView: UIViewRepresentable {
    let anchor: ShareAnchor

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { anchor.view = view }
}

/// The share sheet of the system.
@MainActor private enum ShareSheet {
    /// Together longer than the animation that closes the alert with the warning.
    private static let attempts = 40

    static func show(_ sheet: ShareOut.Sheet, of model: ShareOut, in window: ShareAnchor) async {
        var presenter = topController(in: window)
        for _ in 0..<attempts where presenter == nil {
            try? await Task.sleep(for: .milliseconds(50))
            presenter = topController(in: window)
        }
        // A lock may have come meanwhile.
        guard case .sheet(sheet) = model.step else { return }
        guard let presenter, let fallback = window.view else {
            return model.didFinish(sheet.id, isCompleted: false)
        }
        let files = sheet.files.map { file in SharedFile(url: file) { model.didHandOver(sheet.id) } }
        let controller = UIActivityViewController(activityItems: files, applicationActivities: nil)
        // Nothing from the vault gets to the clipboard, and saving to the same vault makes no sense.
        let ownExtension = UIActivity.ActivityType("\(Bundle.main.bundleIdentifier ?? "").share")
        controller.excludedActivityTypes = [.copyToPasteboard, ownExtension]
        controller.completionWithItemsHandler = { _, isCompleted, _, _ in
            model.didFinish(sheet.id, isCompleted: isCompleted)
        }
        model.closeSheet = { [weak controller] animated in
            controller?.presentingViewController?.dismiss(animated: animated)
        }
        if let popover = controller.popoverPresentationController {
            if let button = model.anchor?.view, button.window != nil {
                popover.sourceView = button
                popover.sourceRect = button.bounds
            } else {
                // The row has scrolled away.
                popover.sourceView = fallback
                popover.sourceRect = CGRect(x: fallback.bounds.midX, y: fallback.bounds.midY, width: 0, height: 0)
                popover.permittedArrowDirections = []
            }
        }
        presenter.present(controller, animated: true)
    }

    /// `nil` while something is being closed.
    private static func topController(in window: ShareAnchor) -> UIViewController? {
        var top = window.view?.window?.rootViewController
        while let next = top?.presentedViewController {
            guard !next.isBeingDismissed, !(next is UIAlertController) else { return nil }
            top = next
        }
        return top
    }
}

private final class SharedFile: NSObject, UIActivityItemSource {
    private let url: URL
    private let onHandOver: () -> Void

    init(url: URL, onHandOver: @escaping () -> Void) {
        self.url = url
        self.onHandOver = onHandOver
    }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { url }

    func activityViewController(
        _ controller: UIActivityViewController, itemForActivityType type: UIActivity.ActivityType?
    ) -> Any? {
        if type != nil { onHandOver() }
        return url
    }
}
#endif
