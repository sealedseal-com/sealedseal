import SealedSealShare
import SealedSealStorage
import SwiftUI
import UIKit

/// The sheet "Save to the vault" in other apps. Everything it does is in `SealedSealShare`.
final class ShareViewController: UIViewController {
    private var model: ShareModel?
    private var isStarted = false

    override func viewDidLoad() {
        super.viewDidLoad()
        // A swipe must not close it before the last file is finished; the sheet has its own buttons.
        isModalInPresentation = true
        let items = (extensionContext?.inputItems ?? []).compactMap { $0 as? NSExtensionItem }
        let model = ShareModel(
            items: items.flatMap { $0.attachments ?? [] }.map { ProvidedItem($0) },
            container: HandoffDescriptor.container(for: .main), capture: PhoneCapture(self), activity: SystemActivity())
        self.model = model
        let host = UIHostingController(
            rootView: ShareView(model: model) { [weak self] in
                self?.extensionContext?.completeRequest(returningItems: nil)
            })
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }

    /// The prompt for Face ID needs the sheet on the screen. Another one is only up to the user.
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !isStarted else { return }
        isStarted = true
        model?.start()
    }

    /// Nobody sees the result any more. It changes nothing about files that are already saved.
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        model?.cancel()
    }
}
