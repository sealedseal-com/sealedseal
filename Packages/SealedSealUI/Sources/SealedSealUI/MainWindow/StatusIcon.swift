import SwiftUI

/// Where content is moving: to iCloud or to this device.
enum TransferMotion { case up, down }

/// The icon of a status. While content moves, it gently nudges in that direction; its size and place never change.
struct StatusIcon: View {
    /// Seconds of rest between two movements.
    private static let rest = 0.6

    let name: String
    /// How much of the ring is drawn, from 0 to 1.
    var share: Double?
    let motion: TransferMotion?
    /// A lazy list may keep rows that have left the screen.
    @State private var isOnScreen = true
    @Environment(\.isCovered) private var isCovered
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: name, variableValue: share).symbolVariableValueMode(.draw)
            .symbolEffect(
                motion == .down ? .wiggle.down : .wiggle.up, options: .repeat(.periodic(delay: Self.rest)),
                isActive: Self.isAnimated(
                    motion, isOnScreen: isOnScreen, isCovered: isCovered, reduceMotion: reduceMotion)
            )
            .onAppear { isOnScreen = true }
            .onDisappear { isOnScreen = false }
    }

    /// With Reduce Motion the icon is still; the percentage tells enough.
    static func isAnimated(
        _ motion: TransferMotion?, isOnScreen: Bool, isCovered: Bool, reduceMotion: Bool
    ) -> Bool {
        motion != nil && isOnScreen && !isCovered && !reduceMotion
    }
}
