import SwiftUI

/// Hides the content of a window. Opaque, because large text and pictures can be recognized through a blur.
struct PrivacyCover: ViewModifier {
    let model: AppModel
    private var isCovered: Bool { model.isCovered }

    func body(content: Content) -> some View {
        content
            .environment(\.isCovered, isCovered)
            .accessibilityHidden(isCovered)
            .overlay {
                if isCovered {
                    CoverView(model: model)
                        // Files can still be dragged from another app into the covered window.
                        .allowsHitTesting(false)
                }
            }
            // An animation would leave the content readable for a moment.
            .transaction(value: isCovered) { $0.disablesAnimations = true }
    }
}

/// What is seen instead of the content. The seal is at the same place as on the locked screen, which often follows.
struct CoverView: View {
    let model: AppModel

    var body: some View {
        FormScreen(picture: .seal, title: Text(verbatim: "SealedSeal")) {
            UnlockFormSpace(biometrics: model.expectedBiometrics, form: model.expectedUnlockForm).hidden()
        }
        // Fills the window also without the picture and the text.
        .background(Theme.Colors.background, ignoresSafeAreaEdges: .all)
    }
}

extension AppModel {
    /// The form of the locked screen under the cover, or of the one that a lock would show.
    var expectedUnlockForm: UnlockModel.Form {
        if case .locked(let unlock) = phase, unlock.form != .unknown { return unlock.form }
        return UnlockModel.form(for: keys.biometrics, isPasswordChosen: false)
    }

    var expectedBiometrics: BiometricStatus {
        if case .locked(let unlock) = phase, unlock.form != .unknown { return unlock.biometrics }
        return keys.biometrics
    }
}
