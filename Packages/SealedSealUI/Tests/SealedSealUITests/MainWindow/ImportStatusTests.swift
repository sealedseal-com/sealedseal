#if os(macOS)
import AppKit
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The progress of an import as it is displayed, without a window, on a common and on a Retina screen.
@MainActor @Suite struct ImportStatusTests {
    /// What the view draws now, with so many pixels for a point whatever the screen of the machine has.
    private func pixels(of host: NSView, scale: Int) throws -> Pixels {
        host.layoutSubtreeIfNeeded()
        let size = host.bounds.size
        let bitmap = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return try Pixels(#require(bitmap.cgImage))
    }

    /// The part of the progress bar that is filled, `nil` without a bar.
    ///
    /// The bar is the longest run of the colors of its two parts and of their mixture where they meet. The accent color
    /// alone is not enough, because the Cancel button in the same row has it too.
    private func shownPart(in host: NSView, scale: Int) throws -> Double? {
        let pixels = try pixels(of: host, scale: scale)
        let (track, accent) = (Self.rgb(Theme.Colors.track), Self.rgb(Theme.Colors.accent))
        var longest = (length: 0, filled: 0)
        for row in 0..<pixels.height {
            var run = (length: 0, filled: 0)
            for column in 0..<pixels.width {
                let color = pixels[column, row]
                let (toTrack, toAccent) = (color.distance(to: track), color.distance(to: accent))
                if toTrack + toAccent < track.distance(to: accent) + 0.03 {
                    run.length += 1
                    if toAccent < toTrack { run.filled += 1 }
                } else {
                    run = (0, 0)
                }
                if run.length > longest.length { longest = run }
            }
        }
        // The bar is 120 points wide.
        guard longest.length > 100 * scale else { return nil }
        return Double(longest.filled) / Double(longest.length)
    }

    private static func rgb(_ color: Color) -> Pixels.RGB {
        let resolved = color.resolve(in: EnvironmentValues())
        return Pixels.RGB(red: Double(resolved.red), green: Double(resolved.green), blue: Double(resolved.blue))
    }

    @Test(arguments: [1, 2]) func barFollowsImport(scale: Int) async throws {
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
                shown = try shownPart(in: host, scale: scale)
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
