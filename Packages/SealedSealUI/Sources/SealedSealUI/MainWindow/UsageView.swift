import Foundation
import SwiftUI

/// How much of the vault is on this device, in the footer of the sidebar.
struct UsageView: View {
    let usage: StorageUsage
    @Environment(\.isTouch) private var isTouch
    @Environment(\.locale) private var locale

    var body: some View {
        let title = Text(isTouch ? .mainWindow("On this device") : .mainWindow("On this Mac"))
        let numbers = UsageNumbers(usage, locale: locale)
        VStack(spacing: 8) {
            UsageLine(title: title, numbers: Text(.mainWindow("\(numbers.local) of \(numbers.vault)")))
            ThinProgressBar(value: Double(usage.localBytes) / Double(max(usage.vaultBytes, 1)), height: 4)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(Text(usage.spoken))
        // VoiceOver then does not announce every change of the number.
        .accessibilityAddTraits(.updatesFrequently)
    }
}

/// Always one line, with a larger text size always two. The numbers never decide, so nothing below moves.
struct UsageLine: View {
    let title: Text
    let numbers: Text
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize > .large {
                VStack(alignment: .leading, spacing: 2) {
                    title
                    numbers.monospacedDigit()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 8) {
                    title
                    Spacer(minLength: 0)
                    numbers.monospacedDigit().layoutPriority(1)
                }
            }
        }
        .lineLimit(1)
        .font(Theme.Fonts.caption)
        .foregroundStyle(Theme.Colors.textSecondary)
        // The largest size with which the longest numbers fit into the sidebar.
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

/// Both numbers in the unit of the whole vault, which only the second one names: "0.88" and "4.92 GB".
struct UsageNumbers: Equatable {
    let local, vault: String

    init(_ usage: StorageUsage, locale: Locale) {
        let units: [UnitInformationStorage] = [.bytes, .kilobytes, .megabytes, .gigabytes, .terabytes, .petabytes]
        var index = 0
        var scale = 1.0
        // From 999.5 the number would be rounded to 1,000.
        while index < units.count - 1, Double(usage.vaultBytes) / scale >= 999.5 {
            index += 1
            scale *= 1_000
        }
        let total = Double(usage.vaultBytes) / scale
        // At most three digits, and as many decimals in both numbers.
        let decimals = index == 0 ? 0 : total < 9.995 ? 2 : total < 99.95 ? 1 : 0
        let least = [1, 0.1, 0.01][decimals]
        let style = FloatingPointFormatStyle<Double>(locale: locale).precision(.fractionLength(decimals))
        let part = Double(usage.localBytes) / scale
        if usage.localBytes == 0 {
            local = 0.formatted(.number.locale(locale))
        } else if part < least / 2 {
            // Something is here, so not zero.
            local = "<" + least.formatted(style)
        } else {
            local = part.formatted(style)
        }
        vault = Measurement(value: total, unit: units[index]).formatted(
            .measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: style).locale(locale))
    }
}

extension StorageUsage {
    /// For VoiceOver, each number with its own unit.
    var spoken: LocalizedStringResource {
        .mainWindow("\(localBytes, format: .vaultSize) of \(vaultBytes, format: .vaultSize)")
    }
}
