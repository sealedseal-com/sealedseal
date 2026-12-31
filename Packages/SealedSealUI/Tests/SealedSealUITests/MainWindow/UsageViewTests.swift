#if os(macOS)
import AppKit
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The used space in the footer of the sidebar, never in a window.
@MainActor @Suite(.timeLimit(.minutes(1))) struct UsageViewTests {
    /// What is here and the whole vault, in bytes.
    nonisolated static let sizes: [(local: Int64, vault: Int64)] = [
        (879_800_000, 4_920_000_000), (1_023_900_000_000, 1_023_900_000_000), (5_000, 900_000_000_000),
        (4_920_000_000, 4_920_000_000), (0, 4_920_000_000), (5_000, 9_990_000_000), (88_800_000_000, 88_800_000_000),
        (888_000_000_000, 888_000_000_000), (888, 888),
    ]

    private func numbers(_ local: Int64, _ vault: Int64, in language: String = "en") -> [String] {
        let numbers = UsageNumbers(
            StorageUsage(vaultBytes: vault, localBytes: local), locale: Locale(identifier: language))
        return [numbers.local, numbers.vault.replacing("\u{A0}", with: " ")]
    }

    /// The line as the user sees it. The Czech texts come from the catalog, see `StringCatalogTests.text`.
    private func line(_ size: (local: Int64, vault: Int64), in language: String, isTouch: Bool) throws -> UsageLine {
        let title: LocalizedStringResource = isTouch ? .mainWindow("On this device") : .mainWindow("On this Mac")
        let usage = StorageUsage(vaultBytes: size.vault, localBytes: size.local)
        let numbers = UsageNumbers(usage, locale: Locale(identifier: language))
        let between = try StringCatalogTests.text(usage.spoken, in: language)
        return UsageLine(
            title: Text(verbatim: try StringCatalogTests.text(title, in: language)),
            numbers: Text(verbatim: numbers.local + between + numbers.vault))
    }

    private func size(_ view: some View, width: CGFloat = 10_000) -> CGSize {
        NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 10_000))
    }

    @Test func bothNumbersHaveUnitOfVault() {
        #expect(numbers(879_800_000, 4_920_000_000) == ["0.88", "4.92 GB"])
        #expect(numbers(879_800_000, 4_920_000_000, in: "cs") == ["0,88", "4,92 GB"])
        #expect(numbers(1_023_900_000_000, 1_023_900_000_000) == ["1.02", "1.02 TB"])
        #expect(numbers(4_920_000_000, 4_920_000_000) == ["4.92", "4.92 GB"])
        #expect(numbers(1_000_000, 5_000_000) == ["1.00", "5.00 MB"])
        #expect(numbers(12_340_000, 56_780_000) == ["12.3", "56.8 MB"])
        #expect(numbers(12_340_000, 567_800_000) == ["12", "568 MB"])
    }

    @Test func unitChangesBeforeFourDigits() {
        #expect(numbers(999_400_000, 999_400_000) == ["999", "999 MB"])
        #expect(numbers(999_600_000, 999_600_000) == ["1.00", "1.00 GB"])
        #expect(numbers(9_996_000, 9_996_000) == ["10.0", "10.0 MB"])
        #expect(numbers(99_960_000, 99_960_000) == ["100", "100 MB"])
    }

    @Test func contentThatIsHereIsNeverZero() {
        #expect(numbers(5_000, 4_920_000_000) == ["<0.01", "4.92 GB"])
        #expect(numbers(5_000, 4_920_000_000, in: "cs") == ["<0,01", "4,92 GB"])
        #expect(numbers(5_000, 900_000_000_000) == ["<1", "900 GB"])
        #expect(numbers(3, 888) == ["3", "888 byte"])
        #expect(numbers(0, 4_920_000_000) == ["0", "4.92 GB"])
    }

    @Test func voiceOverReadsBothUnits() {
        var spoken = StorageUsage(vaultBytes: 4_920_000_000, localBytes: 879_800_000).spoken
        spoken.locale = Locale(identifier: "en")
        #expect(String(localized: spoken).replacing("\u{A0}", with: " ") == "879.8 MB of 4.92 GB")
    }

    /// Nothing is shortened: the line needs no more than the sidebar has.
    @Test(arguments: ["en", "cs"], sizes) func fitsOnOneLine(
        language: String, size: (local: Int64, vault: Int64)
    ) throws {
        let needed = self.size(try line(size, in: language, isTouch: false).fixedSize())
        #expect(needed.width <= 232 - 2 * (12 + 8))
        #expect(needed.height < 20)
        // The text of iPad at the default size has 13 points instead of 12 and its sidebar is wider.
        let onTouch = self.size(try line(size, in: language, isTouch: true).fixedSize())
        #expect(onTouch.width * 13 / 12 <= 280 - 2 * (12 + 8))
    }

    @Test(arguments: ["en", "cs"], [false, true]) func footerKeepsItsHeight(
        language: String, isTouch: Bool
    ) throws {
        for typeSize in [DynamicTypeSize.large, .xLarge, .accessibility5] {
            let heights = try Self.sizes.map { size in
                let usage = StorageUsage(vaultBytes: size.vault, localBytes: size.local)
                let line = try line(size, in: language, isTouch: isTouch)
                let footer = VStack(spacing: 0) {
                    UsageView(usage: usage)
                    line
                }
                .environment(\.isTouch, isTouch).environment(\.dynamicTypeSize, typeSize)
                .environment(\.locale, Locale(identifier: language))
                return self.size(footer, width: isTouch ? 240 : 192).height
            }
            #expect(Set(heights).count == 1, "\(typeSize): \(heights)")
        }
    }

    /// Images of the whole sidebar; see `OffscreenRenderer`.
    @Test(.enabled(if: OffscreenRenderer.directory != nil)) func sidebarImages() async throws {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made up")
        let browser = VaultBrowser(service: service, onLocked: {})
        for (index, size) in Self.sizes.enumerated() {
            browser.usage = StorageUsage(vaultBytes: size.vault, localBytes: size.local)
            try await OffscreenRenderer.render(
                SidebarView(model: browser, onPrompt: { _ in }, onSettings: {}), named: "usage-\(index)",
                size: CGSize(width: 232, height: 300))
        }
    }
}
#endif
