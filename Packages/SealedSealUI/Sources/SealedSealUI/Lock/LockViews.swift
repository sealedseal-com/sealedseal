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

/// The settings of locking on this device.
public struct LockSettingsView: View {
    @Bindable private var autoLock: AutoLock

    public init(autoLock: AutoLock) {
        self.autoLock = autoLock
    }

    public var body: some View {
        Form {
            Picker(selection: $autoLock.minutes) {
                ForEach(AutoLock.choices, id: \.self) { minutes in
                    Text(Duration.seconds(minutes * 60), format: .units(allowed: [.minutes], width: .wide))
                }
            } label: {
                Text(.lock("Lock after inactivity"))
            }
            Text(.lock("The vault also locks when the screen locks and when the Mac goes to sleep."))
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
        }
        .padding(28)
        .frame(width: 460)
        .background(Theme.Colors.background)
        .preferredColorScheme(.dark)
        .tint(Theme.Colors.accent)
    }
}

extension LocalizedStringResource {
    fileprivate static func lock(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, table: "Lock", bundle: .module)
    }
}
