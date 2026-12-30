#if os(macOS)
import AppKit
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The progress of an import as it is displayed, without a window.
@MainActor @Suite struct ImportStatusTests {
    /// The part of the progress bar that is filled, `nil` without a bar. The bar is 120 points wide.
    private func shownPart(in host: NSView) throws -> Double? {
        let pixels = try Pixels(of: host)
        let longest = [Theme.Colors.accent, Theme.Colors.track].map { color in
            Self.longestRun(of: color, in: pixels)
        }
        let scale = Double(pixels.width) / host.bounds.width
        guard longest[0] + longest[1] > Int(100 * scale) else { return nil }
        return Double(longest[0]) / (120 * scale)
    }

    private static func longestRun(of color: Color, in pixels: Pixels) -> Int {
        let resolved = color.resolve(in: EnvironmentValues())
        let wanted = Pixels.RGB(
            red: Double(resolved.red), green: Double(resolved.green), blue: Double(resolved.blue))
        var longest = 0
        for row in 0..<pixels.height {
            var run = 0
            for column in 0..<pixels.width {
                run = pixels[column, row].distance(to: wanted) < 0.06 ? run + 1 : 0
                longest = max(longest, run)
            }
        }
        return longest
    }

    @Test func barFollowsImport() async throws {
        let browser = VaultBrowser(service: InMemoryVaultService(), onLocked: {})
        browser.importProgress = ImportProgress(fileName: "a.mov", finishedFiles: 0, totalFiles: 1, fraction: 0)
        let host = NSHostingView(
            rootView: StatusBar(model: browser).environment(\.colorScheme, .dark).frame(width: 700, height: 41)
                .background(Theme.Colors.background))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(x: 0, y: 0, width: 700, height: 41)

        let steps: [(ImportStep, Double?)] = [
            // Without a known progress there is no bar that would stand at zero.
            (.downloading(nil), nil), (.downloading(0.3), 0.3), (.downloading(0.8), 0.8), (.encrypting(0), 0),
            (.encrypting(0.25), 0.25), (.encrypting(0.5), 0.5), (.encrypting(1), 1),
        ]
        for (step, expected) in steps {
            browser.importProgress?.advance(to: step)
            // The view is updated in a later turn of the run loop.
            var shown: Double?
            for _ in 0..<200 {
                try await Task.sleep(for: .milliseconds(10))
                shown = try shownPart(in: host)
                if let shown, let expected, abs(shown - expected) < 0.05 { break }
                if shown == nil, expected == nil { break }
            }
            if let expected {
                #expect(abs(try #require(shown, "\(step)") - expected) < 0.05, "\(step)")
            } else {
                #expect(shown == nil, "\(step)")
            }
        }
    }
}
#endif
