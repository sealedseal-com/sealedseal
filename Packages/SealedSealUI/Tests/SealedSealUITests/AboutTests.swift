#if os(macOS)
import AppKit
import SwiftUI
import Testing

@testable import SealedSealUI

/// The window is never ordered on the screen.
@MainActor @Suite(.serialized) struct AboutTests {
    private static let info = AboutInfo(name: "SealedSeal", version: "6", copyright: "© 2026 Made Up")

    /// Records what would happen on the screen.
    private final class RecordingWindow: AboutWindow {
        private(set) var isShown = false
        private(set) var showings = 0

        override func makeKeyAndOrderFront(_ sender: Any?) {
            isShown = true
            showings += 1
        }

        override func orderOut(_ sender: Any?) { isShown = false }
    }

    private func shownWindow() -> RecordingWindow {
        let window = RecordingWindow(info: Self.info)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    private func key(_ characters: String, code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }

    // MARK: Texts

    @Test func infoComesFromBundleWithoutBuildNumber() {
        let info = AboutInfo { key in
            [
                "CFBundleName": "SealedSeal", "CFBundleShortVersionString": "6", "CFBundleVersion": "77",
                "NSHumanReadableCopyright": "© 2026 Made Up",
            ][key]
        }
        #expect(info == Self.info)
    }

    @Test(arguments: [("en", "Version 6"), ("cs", "Verze 6")])
    func versionIsOneNumber(language: String, expected: String) throws {
        #expect(try StringCatalogTests.text(Self.info.versionText, in: language, argument: "6") == expected)
    }

    @Test(arguments: [("en", "About", "Version"), ("cs", "O aplikaci", "Verze")])
    func sectionOfSettingsIsTranslated(language: String, title: String, version: String) throws {
        #expect(try StringCatalogTests.text(AboutSection.title, in: language) == title)
        #expect(try StringCatalogTests.text(AboutSection.versionTitle, in: language) == version)
    }

    /// Nothing about the device, the version or the vault.
    @Test func addressOfWebsiteIsPlain() {
        #expect(AboutInfo.website.absoluteString == "https://sealedseal.com")
        #expect(AboutInfo.websiteName == "sealedseal.com")
    }

    // MARK: Window

    @Test func thereIsOneWindow() throws {
        var windows: [RecordingWindow] = []
        let about = AboutPresenter {
            let window = RecordingWindow(info: Self.info)
            windows.append(window)
            return window
        }
        #expect(windows.isEmpty)
        about.show()
        about.show()
        let window = try #require(windows.first)
        #expect(window.showings == 2)
        window.cancelOperation(nil)
        about.show()
        #expect(window.isShown)
        #expect(windows.count == 1)
    }

    @Test func windowHasNoButtonsAndFixedSize() {
        let window = AboutWindow(info: Self.info)
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            #expect(window.standardWindowButton(button)?.isHidden ?? true)
        }
        #expect(window.styleMask.isDisjoint(with: [.closable, .miniaturizable, .resizable]))
    }

    @Test func windowIsNotOneOfTheVault() {
        let window = AboutWindow(info: Self.info)
        #expect(window.canBecomeKey)
        #expect(!window.canBecomeMain)
        #expect(!window.isRestorable)
        #expect(window.isExcludedFromWindowsMenu)
    }

    @Test func escapeCloses() throws {
        let window = shownWindow()
        window.sendEvent(try key("\u{1B}", code: 53))
        #expect(!window.isShown)
    }

    @Test func closeInMenuCloses() throws {
        let window = shownWindow()
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose), keyEquivalent: "w")
        item.target = window
        #expect(menu.performKeyEquivalent(with: try key("w", code: 13, .command)))
        #expect(!window.isShown)
    }

    @Test func losingKeyStateCloses() {
        let window = shownWindow()
        window.resignKey()
        #expect(!window.isShown)
    }

    @Test func escapeGestureOfVoiceOverCloses() {
        let window = shownWindow()
        #expect(window.accessibilityPerformCancel())
        #expect(!window.isShown)
    }

    // MARK: Look

    /// The picture of the seal has no background of its own, so the color of the window is all around it.
    @Test func pictureHasNoBackground() throws {
        let file = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Sources/SealedSealUI/Resources/Images.xcassets/LockSeal.imageset/lock-seal.svg")
            .standardized
        let image = try #require(NSImage(contentsOf: file))
        let frame = CGRect(x: 0, y: 0, width: 240, height: 240)
        let pixels = try Pixels(width: 240, height: 240) { context in
            context.setFillColor(NSColor(Theme.Colors.sealBackground).cgColor)
            context.fill(frame)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: frame)
            NSGraphicsContext.restoreGraphicsState()
        }
        let background = try rgb(Theme.Colors.sealBackground)
        for (left, top) in [(0.0, 0.0), (1, 0), (0, 1), (1, 1)] {
            #expect(pixels.color(atX: left, y: top).distance(to: background) < 0.01)
        }
        // The seal itself was drawn.
        #expect(pixels.color(atX: 0.5, y: 0.5).distance(to: background) > 0.1)
    }

    /// The whole frame of the window, title bar included.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func lookDoesNotDependOnSystem(appearance: NSAppearance.Name) throws {
        let window = AboutWindow(info: Self.info)
        let frame = try #require(window.contentView?.superview)
        var drawn: Result<Pixels, any Error>?
        try #require(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
            drawn = Result { try Pixels(of: frame) }
        }
        let pixels = try #require(drawn).get()
        #expect(window.backgroundColor == NSColor(Theme.Colors.sealBackground))
        #expect(window.titlebarAppearsTransparent)
        let background = try rgb(Theme.Colors.sealBackground)
        // The strip with the title bar, without the rounded corners.
        for left in stride(from: 0.1, through: 0.9, by: 0.1) {
            #expect(pixels.color(atX: left, y: 0.04).distance(to: background) < 0.02)
        }
        #expect(pixels.color(atX: 0.03, y: 0.5).distance(to: background) < 0.02)
        if let directory = OffscreenRenderer.directory {
            let bitmap = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
            try #require(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
                frame.cacheDisplay(in: frame.bounds, to: bitmap)
            }
            let name = "about-window-\(appearance == .aqua ? "light" : "dark").png"
            try bitmap.representation(using: .png, properties: [:])?.write(to: directory.appending(path: name))
        }
    }

    @Test func textIsReadable() throws {
        let background = try rgb(Theme.Colors.sealBackground).luminance
        for color in [Theme.Colors.textPrimary, Theme.Colors.textSecondary] {
            #expect(try (rgb(color).luminance + 0.05) / (background + 0.05) >= 4.5)
        }
    }

    @Test(.enabled(if: OffscreenRenderer.directory != nil)) func renderings() async throws {
        let view = AboutView(info: Self.info) {}
        try await OffscreenRenderer.render(view, named: "about", size: NSHostingView(rootView: view).fittingSize)
    }

    private func rgb(_ color: Color) throws -> Pixels.RGB {
        let color = try #require(NSColor(color).usingColorSpace(.sRGB))
        return .init(red: color.redComponent, green: color.greenComponent, blue: color.blueComponent)
    }
}
#endif
