import Foundation
import SealedSealCore
import Testing

@testable import SealedSealUI

/// The table in "2. Status and progress" of the plan of the sync.
@Suite struct StatusLabelTests {
    struct Row: Sendable, CustomTestStringConvertible {
        let status: ItemStatus
        let english, czech, icon: String
        var isAlsoInCloud = false

        var testDescription: String { english }
    }

    static let table = [
        Row(
            status: ItemStatus(state: .missing, pin: .own), english: "Content is missing", czech: "Obsah chybí",
            icon: "exclamationmark.triangle"),
        Row(
            status: ItemStatus(state: .uploading(percent: 43)), english: "Uploading · 43\u{A0}%",
            czech: "Nahrává se · 43\u{A0}%", icon: "arrow.up.circle"),
        Row(
            status: ItemStatus(state: .waitingForUpload, pin: .own), english: "Waiting for upload",
            czech: "Čeká na nahrání", icon: "icloud.and.arrow.up"),
        Row(
            status: ItemStatus(state: .notUploadedYet), english: "Not uploaded yet from another device",
            czech: "Ještě nenahráno z jiného zařízení", icon: "hourglass"),
        Row(
            status: ItemStatus(state: .downloading(percent: 58), pin: .own), english: "Downloading · 58\u{A0}%",
            czech: "Stahuje se · 58\u{A0}%", icon: "arrow.down.circle"),
        Row(
            status: ItemStatus(state: .onDevice, pin: .own), english: "Pinned on device", czech: "Připnuto v zařízení",
            icon: "pin.fill", isAlsoInCloud: true),
        Row(
            status: ItemStatus(state: .onDevice, pin: .byFolder(FileID())), english: "Pinned on device",
            czech: "Připnuto v zařízení", icon: "pin.fill", isAlsoInCloud: true),
        Row(
            status: ItemStatus(state: .onDevice), english: "On device", czech: "V zařízení", icon: "checkmark.circle",
            isAlsoInCloud: true),
        Row(
            status: ItemStatus(state: .partial), english: "Partly on device", czech: "Částečně v zařízení",
            icon: "circle.dotted"),
        Row(
            status: ItemStatus(state: .inCloudOnly), english: "In iCloud only", czech: "Jen v iCloudu", icon: "icloud"),
    ]

    private func text(_ resource: LocalizedStringResource, in language: String) -> String {
        var resource = resource
        resource.locale = Locale(identifier: language)
        return String(localized: resource)
    }

    @Test(arguments: table) func labelFollowsTable(_ row: Row) {
        let label = StatusText(row.status, isSynchronized: true)
        #expect(text(label.text, in: "en") == row.english)
        #expect(text(label.text, in: "cs") == row.czech)
        #expect(label.icon == row.icon)
        #expect(label.isAlsoInCloud == row.isAlsoInCloud)
        #expect(label.isProblem == (row.status.state == .missing))
    }

    /// On a Mac everything is pinned by the settings, which is not worth a word until there is iCloud.
    @Test(arguments: [ItemState.onlyOnThisDevice, .onDevice], [PinState.none, .own, .everything])
    func vaultWithoutSyncLooksAsBefore(state: ItemState, pin: PinState) {
        let label = StatusText(ItemStatus(state: state, pin: pin), isSynchronized: false)
        #expect(text(label.text, in: "en") == "On device")
        #expect(label.icon == "checkmark.circle" && !label.isAlsoInCloud)
    }

    @Test(arguments: [
        (1, "1 file stays until it is uploaded", "1 soubor zůstane, dokud se nenahraje"),
        (3, "3 files stay until they are uploaded", "3 soubory zůstanou, dokud se nenahrají"),
        (5, "5 files stay until they are uploaded", "5 souborů zůstane, dokud se nenahrají"),
    ])
    func numberOfStayingFilesHasPluralForms(count: Int, english: String, czech: String) {
        let problem = BrowserProblem.filesStay(count: count)
        #expect(text(problem.title, in: "en") == english)
        #expect(text(problem.title, in: "cs") == czech)
        #expect(problem.message == nil)
    }
}
