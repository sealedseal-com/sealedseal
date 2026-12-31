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
                    if isTouch {
                        ScrollView {
                            CenteredPictureColumn(area: area.size, insets: area.safeAreaInsets) {
                                Image("LockSeal", bundle: .module).resizable().accessibilityHidden(true)
                                styled(form)
                            }
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .scrollDismissesKeyboard(.interactively)
                    } else {
                        screen {
                            PictureColumn(availableHeight: area.size.height - 2 * padding) {
                                Image("LockSeal", bundle: .module).resizable().accessibilityHidden(true)
                                form
                            }
                        }
                    }
                }
            }
        }
        .background(Theme.Colors.background)
    }

    private var padding: CGFloat { isTouch ? 24 : 28 }

    private func screen(@ViewBuilder _ column: () -> some View) -> some View {
        let column = styled(column())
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

    private func styled(_ column: some View) -> some View {
        column
            .font(Theme.Fonts.body)
            .foregroundStyle(Theme.Colors.textPrimary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The title is under the middle of the seal, which is in the middle of the display or the window.
    private var isCentered: Bool {
        if case .seal = picture { true } else { false }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                title.multilineTextAlignment(isCentered ? .center : .leading)
                    .frame(maxWidth: isCentered ? .infinity : nil)
                    .font(Theme.Fonts.title).accessibilityAddTraits(.isHeader)
                if let text { Text(text).foregroundStyle(Theme.Colors.textSecondary) }
            }
            content
        }
    }
}

/// A square picture above the middle of a form. It gets smaller when the form would not fit under it.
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
        subviews[0].place(
            at: CGPoint(x: bounds.midX, y: bounds.minY), anchor: .top,
            proposal: ProposedViewSize(width: side, height: side))
        subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + side + Self.spacing), proposal: form)
    }
}

/// The seal in the middle of the whole display and a form under it. Only when the form does not fit there, the seal
/// moves up, and at the top it gets smaller. The rest scrolls.
struct CenteredPictureColumn: Layout {
    private static let spacing: CGFloat = 12
    private static let margin: CGFloat = 12
    private static let sideMargin: CGFloat = 24
    private static let maximumWidth: CGFloat = 440

    /// The part of the display that nothing covers, and what covers the rest: also the software keyboard.
    let area: CGSize
    let insets: EdgeInsets

    /// The place of the seal in the area.
    func seal(formHeight: CGFloat) -> CGRect {
        let room = area.height - 2 * Self.margin - Self.spacing - formHeight
        let sides = PictureColumn.sides
        let side = min(max(room, sides.lowerBound), sides.upperBound, max(area.width - 2 * Self.sideMargin, 0))
        let middle = CGPoint(
            x: (area.width + insets.trailing - insets.leading) / 2,
            y: (area.height + insets.bottom - insets.top) / 2)
        let lowest = area.height - Self.margin - formHeight - Self.spacing - side
        let top = max(min(middle.y - side / 2, lowest), Self.margin)
        return CGRect(x: middle.x - side / 2, y: top, width: side, height: side)
    }

    private var formProposal: ProposedViewSize {
        ProposedViewSize(width: max(min(area.width - 2 * Self.sideMargin, Self.maximumWidth), 0), height: nil)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let form = subviews[1].sizeThatFits(formProposal).height
        let height = seal(formHeight: form).maxY + Self.spacing + form + Self.margin
        return CGSize(width: area.width, height: max(height, area.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let seal = seal(formHeight: subviews[1].sizeThatFits(formProposal).height)
            .offsetBy(dx: bounds.minX, dy: bounds.minY)
        subviews[0].place(at: seal.origin, proposal: ProposedViewSize(seal.size))
        let middle = bounds.minX + area.width / 2
        subviews[1].place(at: CGPoint(x: middle, y: seal.maxY + Self.spacing), anchor: .top, proposal: formProposal)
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
