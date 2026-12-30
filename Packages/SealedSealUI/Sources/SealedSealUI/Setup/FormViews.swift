import SwiftUI

/// What is above the title of a `FormScreen`.
enum FormPicture {
    case symbol(String)
    /// The seal from the icon of the app.
    case seal
}

/// A screen with one centered column: setup, recovery key and unlocking.
struct FormScreen<Content: View>: View {
    let picture: FormPicture
    let title: Text
    let text: LocalizedStringResource?
    @ViewBuilder let content: Content
    @Environment(\.isTouch) private var isTouch

    init(
        picture: FormPicture, title: LocalizedStringResource, text: LocalizedStringResource?,
        @ViewBuilder content: () -> Content
    ) {
        self.picture = picture
        self.title = Text(title)
        self.text = text
        self.content = content()
    }

    init(picture: FormPicture, title: Text, @ViewBuilder content: () -> Content) {
        self.picture = picture
        self.title = title
        text = nil
        self.content = content()
    }

    init(
        icon: String, title: LocalizedStringResource, text: LocalizedStringResource?,
        @ViewBuilder content: () -> Content
    ) {
        self.init(picture: .symbol(icon), title: title, text: text, content: content)
    }

    var body: some View {
        Group {
            switch picture {
            case .symbol(let name):
                screen {
                    VStack(alignment: .leading, spacing: 16) {
                        Image(systemName: name)
                            .font(.system(size: 28))
                            .foregroundStyle(Theme.Colors.accent)
                            .accessibilityHidden(true)
                        form
                    }
                }
            case .seal:
                // The software keyboard makes the area smaller too.
                GeometryReader { area in
                    screen {
                        PictureColumn(availableHeight: area.size.height - 2 * padding) {
                            Image("LockSeal", bundle: .module).resizable().accessibilityHidden(true)
                            form
                        }
                    }
                }
            }
        }
        .background(Theme.Colors.background)
    }

    private var padding: CGFloat { isTouch ? 24 : 28 }

    private func screen(@ViewBuilder _ column: () -> some View) -> some View {
        let column = column()
            .font(Theme.Fonts.body)
            .foregroundStyle(Theme.Colors.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
        return Group {
            if isTouch {
                // Scrolls when the text is large or the software keyboard takes half of the screen.
                ScrollView {
                    column.frame(maxWidth: 440).padding(padding).frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
            } else {
                column.frame(width: 400).padding(padding)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                title.font(Theme.Fonts.title).accessibilityAddTraits(.isHeader)
                if let text { Text(text).foregroundStyle(Theme.Colors.textSecondary) }
            }
            content
        }
    }
}

/// A square picture above a form. It gets smaller when the form would not fit under it.
struct PictureColumn: Layout {
    static let sides: ClosedRange<CGFloat> = 48...150
    private static let spacing: CGFloat = 16

    let availableHeight: CGFloat

    func pictureSide(width: CGFloat?, rest: CGFloat) -> CGFloat {
        let side = min(max(availableHeight - rest - Self.spacing, Self.sides.lowerBound), Self.sides.upperBound)
        return min(side, width ?? side)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let form = subviews[1].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let side = pictureSide(width: proposal.width, rest: form.height)
        return CGSize(width: max(form.width, side), height: side + Self.spacing + form.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let form = ProposedViewSize(width: bounds.width, height: nil)
        let side = pictureSide(width: bounds.width, rest: subviews[1].sizeThatFits(form).height)
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: side, height: side))
        subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + side + Self.spacing), proposal: form)
    }
}

/// A field for a secret. Always a secure one, because the system then refuses to copy, cut or drag the text out.
struct LabeledField: View {
    let label: LocalizedStringResource
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
                .accessibilityHidden(true)
            SecureField(text: $text, prompt: noPrompt) { Text(label) }
                .labelsHidden()
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(minHeight: Theme.Metrics.controlHeight)
                .background(Theme.Colors.control, in: shape)
                .overlay(shape.strokeBorder(Theme.Colors.controlBorder))
        }
    }

    /// Without it the label would be repeated inside the empty field.
    private var noPrompt: Text { Text(verbatim: "") }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius) }
}

struct NewPasswordFields: View {
    @Binding var newPassword: NewPassword

    var body: some View {
        LabeledField(label: .setup("New password"), text: $newPassword.password)
        LabeledField(label: .setup("New password again"), text: $newPassword.confirmation)
        switch newPassword.visibleProblem {
        case .tooShort:
            ErrorText(.setup("Use at least \(NewPassword.minimumLength) characters."))
        case .different: ErrorText(.setup("The passwords are not the same."))
        case nil:
            Text(.setup("Use at least \(NewPassword.minimumLength) characters."))
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
        }
    }
}

struct ErrorText: View {
    let message: LocalizedStringResource

    init(_ message: LocalizedStringResource) { self.message = message }

    var body: some View {
        Label {
            Text(message)
        } icon: {
            Image(systemName: "exclamationmark.circle")
        }
        .foregroundStyle(Theme.Colors.error)
        .onAppear { AccessibilityNotification.Announcement(String(localized: message)).post() }
    }
}

/// The main button of a form; it reacts to Return and shows that work is in progress.
struct SubmitButton: View {
    let title: LocalizedStringResource
    var icon: String?
    let isWorking: Bool
    let isEnabled: Bool
    var isDefault = true
    let action: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Very large text needs the whole width.
        let layout =
            typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(spacing: 8))
        Button(action: action) {
            ZStack {
                layout {
                    if let icon { Image(systemName: icon).imageScale(.large).accessibilityHidden(true) }
                    Text(title)
                }
                .opacity(isWorking ? 0 : 1)
                if isWorking { ProgressView().controlSize(.small) }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.themePrimary)
        .keyboardShortcut(isDefault ? .defaultAction : nil)
        .disabled(!isEnabled)
    }
}

/// A centered text in the accent color, for another way to do the same.
struct LinkButton: View {
    let title: LocalizedStringResource
    let action: () -> Void
    @Environment(\.isTouch) private var isTouch
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Text(title)
                .foregroundStyle(Theme.Colors.accent)
                .multilineTextAlignment(.center)
                .frame(minHeight: isTouch ? Theme.Metrics.controlHeight : 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.4)
        .frame(maxWidth: .infinity)
    }
}
