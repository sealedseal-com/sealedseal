import SwiftUI

/// The whole content of the window.
public struct RootView: View {
    private let model: AppModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.isTouch) private var isTouch
    /// Here, so that it survives an open viewer.
    @State private var layout = MainWindowView.ItemLayout.list

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        screen
            .modifier(ShareOutPresentation(model: model.shareOut))
            // Very large text needs the whole width also on iPad.
            .environment(\.isNarrow, sizeClass == .compact || typeSize.isAccessibilitySize)
            .background(Theme.Colors.background)
            .modifier(PrivacyCover(model: model))
            .preferredColorScheme(.dark)
            .tint(Theme.Colors.accent)
            .environment(model.sync)
            .environment(isTouch ? model.shareOut : nil)
            .task { await model.start() }
    }

    @ViewBuilder private var screen: some View {
        // The warning is above everything. Then a new recovery key, also when the vault locked meanwhile: it cannot be
        // shown again and the old one no longer works. The Mac shows it in the window with the settings.
        if model.sharing.isSharing {
            SharingWarningView(model: model)
        } else if isTouch, case .recoveryKey(let recoveryKey) = model.keys.screen {
            RecoveryKeyView(model: recoveryKey, notice: model.sync.keyNotice)
        } else {
            phase
        }
    }

    @ViewBuilder private var phase: some View {
        switch model.phase {
        case .loading:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let error):
            FormScreen(
                icon: "exclamationmark.triangle", title: .setup("The vault could not be opened"), text: error.message
            ) {
                SubmitButton(title: .common("Try Again"), isWorking: false, isEnabled: true) {
                    Task { await model.start() }
                }
            }
        case .setup(let setup): SetupView(model: setup)
        case .cloudUnknown:
            CloudUnknownView(onTryAgain: { await model.start() }, onCreate: { model.createVaultAnyway() })
        case .join(let join): JoinView(model: join)
        case .recoveryKey(let recoveryKey): RecoveryKeyView(model: recoveryKey)
        case .locked(let unlock): UnlockView(model: unlock)
        case .recovery(let recovery), .joinRecovery(let recovery): RecoveryView(model: recovery)
        case .unlocked(let browser):
            if let viewer = model.viewer {
                ViewerView(model: viewer).id(ObjectIdentifier(viewer))
            } else if model.isShowingSettings {
                PhoneSettingsView(model: model)
            } else {
                VStack(spacing: 0) {
                    if model.keys.isRecoveryKeyDamaged {
                        DamagedRecoveryKeyBanner { model.openSettings() }
                    }
                    MainWindowView(
                        model: browser, layout: $layout, onSettings: isTouch ? { model.openSettings() } : nil)
                }
            }
        }
    }
}
