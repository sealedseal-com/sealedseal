import SwiftUI

/// The whole content of the window.
public struct RootView: View {
    private let model: AppModel
    private let showsMemoryOnlyNotice: Bool

    /// `showsMemoryOnlyNotice` warns that the vault is not stored; for builds without the real storage.
    public init(model: AppModel, showsMemoryOnlyNotice: Bool = false) {
        self.model = model
        self.showsMemoryOnlyNotice = showsMemoryOnlyNotice
    }

    public var body: some View {
        VStack(spacing: 0) {
            if showsMemoryOnlyNotice {
                Text(.setup("Test version: the vault exists only in memory and disappears when you quit the app."))
                    .font(Theme.Fonts.bodyEmphasized)
                    .foregroundStyle(Theme.Colors.onAccent)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(Theme.Colors.accent)
            }
            screen
        }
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
        case .unlocked:
            // The main window comes with https://github.com/sealedseal-com/sealedseal/issues/23.
            FormScreen(icon: "lock.open", title: .setup("The vault is unlocked"), text: nil) {
                Button {
                    Task { await model.lock() }
                } label: {
                    Label {
                        Text(.common("Lock"))
                    } icon: {
                        Image(systemName: "lock")
                    }.frame(maxWidth: .infinity)
                }
                .buttonStyle(.themeSecondary)
            }
        }
    }
}
