import Foundation
import SealedSealCore
import SwiftUI
import Testing

@testable import SealedSealUI

/// The table in "2. Status and progress" of the plan of the sync.
@Suite struct StatusLabelTests {
    struct Row: Sendable, CustomTestStringConvertible {
        let status: ItemStatus
        let english, czech, icon: String
        /// The percentage in the text.
        var part = ""
        var isAlsoInCloud = false
        /// What the help text and VoiceOver add.
        var note: String?

        var testDescription: String { english }
    }

    static let table = [
        Row(
            status: ItemStatus(state: .missing, mode: .alwaysOffline, source: .own), english: "Content is missing",
            czech: "Obsah chybí",
            icon: "exclamationmark.triangle"),
        Row(
            status: ItemStatus(state: .uploading(percent: 43)), english: "Uploading · 43\u{A0}%",
            czech: "Nahrává se · 43\u{A0}%", icon: "arrow.up.circle", part: "43\u{A0}%"),
        Row(
            status: ItemStatus(state: .waitingForUpload, mode: .alwaysOffline, source: .own),
            english: "Waiting for upload",
            czech: "Čeká na nahrání", icon: "icloud.and.arrow.up"),
        Row(
            status: ItemStatus(state: .waitingForWiFi), english: "Waiting for Wi-Fi", czech: "Čeká na Wi-Fi",
            icon: "wifi"),
        Row(
            status: ItemStatus(state: .finishing), english: "Finishing", czech: "Dokončuje se",
            icon: "checkmark.icloud"),
        Row(
            status: ItemStatus(state: .notUploadedYet), english: "Not uploaded yet from another device",
            czech: "Ještě nenahráno z jiného zařízení", icon: "hourglass"),
        Row(
            status: ItemStatus(state: .notUploadedYet, mode: .alwaysOffline, source: .folder(FileID())),
            english: "Will download once the other device uploads it",
            czech: "Stáhne se, až ho druhé zařízení nahraje", icon: "hourglass"),
        Row(
            status: ItemStatus(state: .uploadingElsewhere(percent: 13)),
            english: "Uploading from another device · 13\u{A0}%",
            czech: "Nahrává se z jiného zařízení · 13\u{A0}%", icon: "arrow.up.circle.dotted", part: "13\u{A0}%"),
        Row(
            status: ItemStatus(state: .uploadingElsewhere(percent: 13), isKeptBySettings: true),
            english: "Uploading from another device · 13\u{A0}%",
            czech: "Nahrává se z jiného zařízení · 13\u{A0}%", icon: "arrow.up.circle.dotted", part: "13\u{A0}%",
            note: "Will download once the other device uploads it"),
        Row(
            status: ItemStatus(state: .downloading(percent: 58), mode: .alwaysOffline, source: .own),
            english: "Downloading · 58\u{A0}%",
            czech: "Stahuje se · 58\u{A0}%", icon: "arrow.down.circle", part: "58\u{A0}%"),
        Row(
            status: ItemStatus(state: .onDevice, mode: .alwaysOffline, source: .own), english: "On device",
            czech: "V zařízení",
            icon: "pin.fill", isAlsoInCloud: true),
        Row(
            status: ItemStatus(state: .onDevice, mode: .alwaysOffline, source: .folder(FileID())),
            english: "On device",
            czech: "V zařízení", icon: "pin.fill", isAlsoInCloud: true),
        Row(
            status: ItemStatus(state: .onDevice), english: "On device", czech: "V zařízení", icon: "checkmark.circle",
            isAlsoInCloud: true),
        Row(
            status: ItemStatus(state: .partial(percent: 12)), english: "On device · 12\u{A0}%",
            czech: "V zařízení · 12\u{A0}%", icon: "circle", part: "12\u{A0}%"),
        Row(
            status: ItemStatus(state: .inCloudOnly), english: "In iCloud only", czech: "Jen v iCloudu", icon: "icloud"),
    ]

    /// What the code gives to the system, with the real arguments, but without the plural forms.
    private func shown(_ resource: LocalizedStringResource) -> String {
        var resource = resource
        resource.locale = Locale(identifier: "en")
        return String(localized: resource)
    }

    @Test(arguments: table) func labelFollowsTable(_ row: Row) throws {
        let label = StatusText(row.status, isSynchronized: true)
        #expect(shown(label.text) == row.english)
        #expect(try StringCatalogTests.text(label.text, in: "en", argument: row.part) == row.english)
        #expect(try StringCatalogTests.text(label.text, in: "cs", argument: row.part) == row.czech)
        #expect(label.icon == row.icon)
        #expect(label.isAlsoInCloud == row.isAlsoInCloud)
        #expect(label.note.map(shown) == row.note ?? (row.isAlsoInCloud ? "Also in iCloud" : nil))
        #expect(label.isProblem == (row.status.state == .missing))
    }

    /// Everything else is still, also when something of the item moves.
    @Test(arguments: table) func onlyMovingTransferMovesIcon(_ row: Row) {
        let still = StatusText(row.status, isSynchronized: true)
        #expect(still.motion == nil)
        let moving = StatusText(ItemStatus(state: row.status.state, isMoving: true), isSynchronized: true)
        switch row.status.state {
        case .uploading, .uploadingElsewhere: #expect(moving.motion == .up)
        case .downloading: #expect(moving.motion == .down)
        default: #expect(moving.motion == nil)
        }
    }

    @MainActor @Test func iconIsStillWhenNobodyShouldSeeItMove() {
        func isAnimated(
            _ motion: TransferMotion?, isOnScreen: Bool = true, isCovered: Bool = false, reduceMotion: Bool = false
        ) -> Bool {
            StatusIcon.isAnimated(
                motion, isOnScreen: isOnScreen, isCovered: isCovered, reduceMotion: reduceMotion)
        }
        #expect(isAnimated(.up) && isAnimated(.down))
        #expect(!isAnimated(nil))
        #expect(!isAnimated(.up, isOnScreen: false))
        #expect(!isAnimated(.up, isCovered: true))
        #expect(!isAnimated(.up, reduceMotion: true))
    }

    /// In every state, in the icon of the state or next to the text.
    @Test func iconsTellModesApart() throws {
        let states: [ItemState] = [.onDevice, .inCloudOnly, .partial(percent: 12), .waitingForUpload]
        for state in states {
            let icons = StorageMode.allCases.map { mode in
                let label = StatusText(ItemStatus(state: state, mode: mode, source: .own), isSynchronized: true)
                #expect(label.mode == (mode == .automatic ? nil : mode))
                return [label.icon] + (label.isModeInIcon ? [] : [label.mode?.icon].compactMap(\.self))
            }
            #expect(Set(icons).count == 3, "\(state)")
        }
        let online = StatusText(ItemStatus(state: .inCloudOnly, mode: .alwaysOnline), isSynchronized: true)
        #expect(online.icon == "icloud.fill" && online.isModeInIcon)
        for (mode, czech) in zip(StorageMode.allCases, ["Automaticky", "Vždy offline", "Vždy online"]) {
            #expect(try StringCatalogTests.text(mode.title, in: "cs", argument: "") == czech)
        }
    }

    /// Both read "On device", and VoiceOver does not read out a pin.
    @Test func offlineFileIsClearToVoiceOver() throws {
        let offline = StatusText(ItemStatus(state: .onDevice, mode: .alwaysOffline, source: .own), isSynchronized: true)
        let title = try #require(offline.iconTitle)
        #expect(shown(title) == "Always Offline")
        #expect(try StringCatalogTests.text(title, in: "cs", argument: "") == "Vždy offline")
        #expect(StatusText(ItemStatus(state: .onDevice), isSynchronized: true).iconTitle == nil)
        // Its mode is a second icon with a title of its own.
        let waiting = ItemStatus(state: .waitingForUpload, mode: .alwaysOffline, source: .own)
        #expect(StatusText(waiting, isSynchronized: true).iconTitle == nil)
    }

    #if os(macOS)
    @MainActor private func width(
        _ words: String, _ percent: Int, size: CGFloat = 12, in space: CGFloat? = nil
    ) -> CGFloat {
        let view = WordsWithPart(words: words, part: StatusText.part(percent)).font(.system(size: size))
        let host = NSHostingController(rootView: view)
        return host.sizeThatFits(in: CGSize(width: space ?? 10_000, height: 1000)).width
    }

    /// The words before the number in both languages.
    private static func words(ofOtherDevice: Bool = false) throws -> [String] {
        let rows = table.filter { row in
            let isOther = if case .uploadingElsewhere = row.status.state { true } else { false }
            return !row.part.isEmpty && isOther == ofOtherDevice
        }
        return try rows.flatMap { row in
            let label = StatusText(row.status, isSynchronized: true)
            #expect(label.part == row.part)
            #expect(label.words(in: Locale(identifier: "en")) + row.part == row.english)
            return try ["en", "cs"].map {
                String(try StringCatalogTests.text(label.text, in: $0, argument: row.part).dropLast(row.part.count))
            }
        }
    }

    @MainActor @Test func percentageFitsNarrowestTile() throws {
        let words = try Self.words()
        #expect(words.count == 6)
        let space =
            ItemsView.tileWidth - 2 * ItemTile.statusPadding - StatusLabel.iconWidth - StatusLabel.spacing
        for words in words {
            // Whole, so in the space without a limit.
            #expect(width(words, 100) <= space, "\(words)")
            // Nothing moves while the number grows.
            #expect(Set([1, 9, 10, 53, 99, 100].map { width(words, $0) }).count == 1)
        }
    }

    /// Larger text than on the Mac: the words give way, and the number keeps its space.
    @MainActor @Test func wordsGiveWayToPercentage() throws {
        let number = width("", 100, size: 19)
        #expect(number > 50)
        for words in try Self.words() + Self.words(ofOtherDevice: true) {
            #expect(width(words, 100, size: 19) > 130)
            #expect(width(words, 100, size: 19, in: 130) <= 130)
            #expect(width(words, 100, size: 19, in: 1) >= number)
        }
    }
    #endif

    /// "On device" with a number would not say what the number is.
    @Test func partOnDeviceIsClearToVoiceOver() throws {
        let label = StatusText(ItemStatus(state: .partial(percent: 12)), isSynchronized: true)
        #expect(label.share == 0.12)
        let spoken = try #require(label.spoken)
        #expect(shown(spoken) == "12\u{A0}% of the content is on this device")
        #expect(
            try StringCatalogTests.text(spoken, in: "cs", argument: "12\u{A0}%")
                == "V tomto zařízení je 12\u{A0}% obsahu")
        let complete = StatusText(ItemStatus(state: .onDevice), isSynchronized: true)
        #expect(complete.share == nil && complete.spoken == nil)
    }

    /// The modes are not worth a word until there is iCloud.
    @Test(arguments: [ItemState.onlyOnThisDevice, .onDevice], StorageMode.allCases)
    func vaultWithoutSyncLooksAsBefore(state: ItemState, mode: StorageMode) {
        let label = StatusText(ItemStatus(state: state, mode: mode, source: .own), isSynchronized: false)
        #expect(shown(label.text) == "On device")
        #expect(label.icon == "checkmark.circle" && !label.isAlsoInCloud && label.mode == nil)
    }

    @Test(arguments: [
        (1, "1 file stays until it is uploaded", "1 soubor zůstane, dokud se nenahraje"),
        (3, "3 files stay until they are uploaded", "3 soubory zůstanou, dokud se nenahrají"),
        (5, "5 files stay until they are uploaded", "5 souborů zůstane, dokud se nenahrají"),
    ])
    func numberOfStayingFilesHasPluralForms(count: Int, english: String, czech: String) throws {
        let problem = BrowserProblem.filesStay(count: count)
        #expect(shown(problem.title).hasPrefix("\(count) "))
        for (language, expected) in [("en", english), ("cs", czech)] {
            let text = try StringCatalogTests.text(problem.title, in: language, argument: "\(count)", count: count)
            #expect(text == expected)
        }
        #expect(problem.message == nil)
    }
}
