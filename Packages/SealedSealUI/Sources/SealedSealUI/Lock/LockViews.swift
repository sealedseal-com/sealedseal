import SwiftUI

/// Hides the content of a window. Opaque, because large text and pictures can be recognized through a blur.
struct PrivacyCover: ViewModifier {
    let isCovered: Bool

    func body(content: Content) -> some View {
        content
            .accessibilityHidden(isCovered)
            .overlay {
                if isCovered {
                    CoverView()
                        // Files can still be dragged from another app into the covered window.
                        .allowsHitTesting(false)
                }
            }
            // An animation would leave the content readable for a moment.
            .transaction(value: isCovered) { $0.disablesAnimations = true }
    }
}

/// What is seen instead of the content.
struct CoverView: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.fill")
                .font(.system(size: 28))
                .foregroundStyle(Theme.Colors.accent)
                .accessibilityHidden(true)
            Text(verbatim: "SealedSeal").font(Theme.Fonts.title).foregroundStyle(Theme.Colors.textPrimary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Colors.background)
        .ignoresSafeArea()
    }
}
