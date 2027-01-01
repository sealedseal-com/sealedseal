import SwiftUI

/// Colors, type and sizes of the design in `docs/design/`. The app is always dark.
public enum Theme {
    public enum Colors {
        public static let background = Color(hex: 0x16181C)
        public static let sidebar = Color(hex: 0x111316)
        public static let player = Color(hex: 0x0E1013)
        /// The dark blue behind the seal with the door, `assets/brand/lock-seal.svg`, in the About window.
        static let sealBackground = Color(hex: 0x102235)
        /// Lines between the parts of a window.
        public static let border = Color(hex: 0x262A31)
        /// Lines between rows of a list.
        public static let rowSeparator = Color(hex: 0x22262C)
        /// Outlines of buttons and fields; also the selected part of a switch.
        public static let controlBorder = Color(hex: 0x343943)
        /// The background of fields and of a switch.
        public static let control = Color(hex: 0x1F2329)
        /// The empty part of a progress bar.
        public static let track = Color(hex: 0x2A2E35)
        public static let sidebarSelection = Color(hex: 0x23272E)
        public static let rowSelection = Color(hex: 0x1E2228)

        public static let textPrimary = Color(hex: 0xE8EAED)
        public static let textSecondary = Color(hex: 0xA2A8B3)
        public static let accent = Color(hex: 0x7FE3D8)
        /// Text and icons on the accent color.
        public static let onAccent = Color(hex: 0x0B1F1D)
        /// Error messages. Not part of the palette in the design.
        public static let error = Color(hex: 0xF2A09A)
    }

    /// The pictures of folders and of files without a thumbnail. The gradients go from the top down.
    enum ItemIcons {
        static let folderBack = Gradient(colors: [Color(hex: 0x4FB9B0), Color(hex: 0x3FA39B)])
        /// Also the turned corner of a file.
        static let folderFront = Gradient(colors: [Color(hex: 0x9DF0E6), Color(hex: 0x68D2C7)])
        static let folderEdge = Color.white.opacity(0.55)
        static let sheet = Gradient(colors: [Color(hex: 0xFBFDFD), Color(hex: 0xDDE5E8)])
        static let sign = Color(hex: 0x2F9A91)
        static let signWithIncreasedContrast = Color(hex: 0x12635C)
    }

    public enum Fonts {
        #if os(macOS)
        public static let title = Font.system(size: 22, weight: .semibold)
        static let bodySize: CGFloat = 13
        public static let body = Font.system(size: bodySize)
        public static let bodyEmphasized = Font.system(size: 13, weight: .semibold)
        public static let caption = Font.system(size: 12)
        /// Only in pictures made by tests, smaller in the same ratio as the other text.
        static let barLabel = Font.system(size: 8.5)
        static let barIcon = Font.system(size: 15)
        /// In front of an item while selecting.
        static let rowMark = Font.system(size: 16)
        /// Headings of columns and sections; shown in capitals with `sectionHeadingTracking`.
        public static let sectionHeading = Font.system(size: 11, weight: .semibold)
        static let viewerTitle = Font.system(size: 15, weight: .semibold)
        static let recoveryKey = Font.system(size: 17, weight: .medium, design: .monospaced)
        static let typedRecoveryKey = Font.system(size: 13, design: .monospaced)
        #else
        // Text styles, because only they follow the text size chosen in the system.
        public static let title = Font.title2.weight(.semibold)
        public static let body = Font.body
        public static let bodyEmphasized = Font.body.weight(.semibold)
        public static let caption = Font.footnote
        /// The bar at the bottom of a narrow window.
        static let barLabel = Font.caption2
        static let barIcon = Font.title3
        static let rowMark = title
        public static let sectionHeading = Font.caption.weight(.semibold)
        static let viewerTitle = Font.headline
        static let recoveryKey = Font.system(.body, design: .monospaced, weight: .medium)
        static let typedRecoveryKey = Font.system(.footnote, design: .monospaced)
        #endif
        public static let sectionHeadingTracking: CGFloat = 0.66
    }

    public enum Metrics {
        /// Rows of the sidebar and parts of a switch.
        public static let smallRadius: CGFloat = 7
        /// Buttons and fields.
        public static let controlRadius: CGFloat = 9
        public static let controlHeight: CGFloat = 44
        /// Where everything in a narrow window starts, from its edge.
        static let narrowEdge: CGFloat = 16
        #if os(macOS)
        public static let sidebarWidth: CGFloat = 232
        #else
        public static let sidebarWidth: CGFloat = 280
        #endif
    }
}

extension Color {
    fileprivate init(hex: UInt32) {
        self.init(
            .sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}

/// The main action of a screen: dark text on the accent color. Disabled it loses the accent color, not the contrast.
public struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        ThemedButton(
            configuration: configuration, font: Theme.Fonts.bodyEmphasized,
            foreground: isEnabled ? Theme.Colors.onAccent : Theme.Colors.textSecondary,
            background: isEnabled ? Theme.Colors.accent : Theme.Colors.control, border: .clear, disabledOpacity: 1)
    }
}

/// Any other action: an outline without a fill.
public struct SecondaryButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        ThemedButton(
            configuration: configuration, font: Theme.Fonts.body, foreground: Theme.Colors.textPrimary,
            background: .clear, border: Theme.Colors.controlBorder, disabledOpacity: 0.4)
    }
}

extension ButtonStyle where Self == PrimaryButtonStyle {
    public static var themePrimary: PrimaryButtonStyle { PrimaryButtonStyle() }
}

extension ButtonStyle where Self == SecondaryButtonStyle {
    public static var themeSecondary: SecondaryButtonStyle { SecondaryButtonStyle() }
}

private struct ThemedButton: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isTouch) private var isTouch
    let configuration: ButtonStyleConfiguration
    let font: Font
    let foreground: Color
    let background: Color
    let border: Color
    let disabledOpacity: Double

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius)
        configuration.label
            .font(font)
            .foregroundStyle(foreground)
            .multilineTextAlignment(isTouch ? .center : .leading)
            .padding(.horizontal, 16)
            // Large text can need more lines.
            .padding(.vertical, isTouch ? 6 : 0)
            .frame(minHeight: Theme.Metrics.controlHeight)
            .background(background, in: shape)
            .overlay(shape.strokeBorder(border))
            .contentShape(shape)
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : disabledOpacity)
    }
}
