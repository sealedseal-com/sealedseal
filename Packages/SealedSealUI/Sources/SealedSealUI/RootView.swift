import SwiftUI

/// The whole content of the window.
public struct RootView: View {
    private let model: AppModel
    /// Here, so that it survives an open viewer.
    @State private var layout = MainWindowView.ItemLayout.list

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        screen
            .background(Theme.Colors.background)
            .modifier(PrivacyCover(isCovered: model.isCovered))
            .preferredColorScheme(.dark)
            .tint(Theme.Colors.accent)
            .task { await model.start() }
    }

    @ViewBuilder private var screen: some View {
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
        case .recoveryKey(let recoveryKey): RecoveryKeyView(model: recoveryKey)
        case .locked(let unlock): UnlockView(model: unlock)
        case .recovery(let recovery): RecoveryView(model: recovery)
        case .unlocked(let browser):
            if let viewer = model.viewer {
                ViewerView(model: viewer).id(ObjectIdentifier(viewer))
            } else {
                VStack(spacing: 0) {
                    #if os(macOS)
                    // Leads to the settings, which exist only on the Mac.
                    if model.keys.isRecoveryKeyDamaged { DamagedRecoveryKeyBanner() }
                    #endif
                    MainWindowView(model: browser, layout: $layout)
                }
            }
        }
    }
}
