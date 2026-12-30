#if os(macOS)
import AppKit
import SwiftUI

/// Renders a view to a PNG without any window, for looking at the design in both languages.
///
/// Off by default: `SEALEDSEAL_RENDER_DIR=/some/folder make test TEST_PACKAGES=Packages/SealedSealUI`.
/// The images are never committed.
@MainActor enum OffscreenRenderer {
    nonisolated static let directory = ProcessInfo.processInfo.environment["SEALEDSEAL_RENDER_DIR"]
        .map { URL(filePath: $0, directoryHint: .isDirectory) }

    static func render(
        _ view: some View, named name: String, size: CGSize = CGSize(width: 1280, height: 800),
        languages: [String] = ["en", "cs"], when isReady: () -> Bool = { true }
    ) async throws {
        guard let directory else { return }
        for language in languages {
            let host = NSHostingView(
                rootView: view.environment(\.locale, Locale(identifier: language))
                    .environment(\.colorScheme, .dark).frame(width: size.width, height: size.height))
            host.appearance = NSAppearance(named: .darkAqua)
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let end = ContinuousClock.now + .seconds(20)
            while !isReady(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
            try await Task.sleep(for: .milliseconds(100))
            guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                throw CocoaError(.fileWriteUnknown)
            }
            host.cacheDisplay(in: host.bounds, to: bitmap)
            guard let png = bitmap.representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try png.write(to: directory.appending(path: "\(name)-\(language).png"))
        }
    }
}
#endif
