import Foundation
import SealedSealCore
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
            status: ItemStatus(state: .notUploadedYet), english: "Not uploaded yet from another device",
            czech: "Ještě nenahráno z jiného zařízení", icon: "hourglass"),
        Row(
            status: ItemStatus(state: .downloading(percent: 58), mode: .alwaysOffline, source: .own),
            english: "Downloading · 58\u{A0}%",
            czech: "Stahuje se · 58\u{A0}%", icon: "arrow.down.circle", part: "58\u{A0}%"),
        Row(
            status: ItemStatus(state: .onDevice, mode: .alwaysOffline, source: .own), english: "Pinned on device",
            czech: "Připnuto v zařízení",
            icon: "pin.fill", isAlsoInCloud: true),
        Row(
            status: ItemStatus(state: .onDevice, mode: .alwaysOffline, source: .folder(FileID())),
            english: "Pinned on device",
            czech: "Připnuto v zařízení", icon: "pin.fill", isAlsoInCloud: true),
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
        #expect(label.isProblem == (row.status.state == .missing))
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
