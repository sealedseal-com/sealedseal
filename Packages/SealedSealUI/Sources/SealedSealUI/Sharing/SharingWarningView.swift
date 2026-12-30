import SwiftUI

/// Shown instead of everything else while the device is sharing.
struct SharingWarningView: View {
    let model: AppModel

    private var screen: SharingVerdict { model.sharing.screen }
    private var audio: SharingVerdict { model.sharing.audio }

    var body: some View {
        VStack(spacing: 0) {
            // The screen is the more serious one; the audio is then only mentioned below.
            if case .shared(let target) = screen {
                FormScreen(
                    icon: "rectangle.on.rectangle", title: Self.screenTitle,
                    text: .sharing("The vault can be opened only after you stop mirroring or recording the screen.")
                ) {
                    TargetText(target: target)
                    if case .shared(let audioTarget) = audio {
                        WarningBox(text: Self.audioTitle)
                        TargetText(target: audioTarget)
                    }
                    keyNote
                }
            } else if case .shared(let target) = audio {
                FormScreen(
                    icon: "hifispeaker", title: Self.audioTitle,
                    text: .sharing(
                        "The vault can be opened only after you switch the audio back to this device or to headphones.")
                ) {
                    TargetText(target: target)
                    keyNote
                }
            }
        }
        .onAppear {
            // Without the name of the target.
            let title = screen.isShared ? Self.screenTitle : Self.audioTitle
            AccessibilityNotification.Announcement(String(localized: title)).post()
        }
    }

    @ViewBuilder private var keyNote: some View {
        if model.hasUnconfirmedRecoveryKey {
            WarningBox(text: .sharing("Your new recovery key is hidden. It appears again when the sharing ends."))
        }
    }

    private static var screenTitle: LocalizedStringResource { .sharing("Careful, you are sharing your screen") }
    private static var audioTitle: LocalizedStringResource { .sharing("Careful, audio is going to another device") }
}

private struct TargetText: View {
    let target: String?

    var body: some View {
        if let target {
            Text(.sharing("Target: \(target)")).foregroundStyle(Theme.Colors.textSecondary)
        }
    }
}
