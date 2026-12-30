#if os(macOS)
import AppKit
import SealedSealCore
import SwiftUI
import Testing

@testable import SealedSealUI

/// The names are decrypted, so the field for them must not give them to the clipboard. The window is never shown.
@MainActor @Suite struct NameSheetTests {
    private final class Results {
        var names: [String?] = []
    }

    private let results = Results()
    private let window: NSWindow

    init() {
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 240), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
    }

    /// The field with its editor, once the sheet has moved the focus there.
    private func openSheet(name: String) async throws -> (field: NSTextField, editor: NSTextView) {
        let title = LocalizedStringResource.mainWindow("Rename")
        let sheet = NameSheet(title: title, action: title, name: name) { [results] in results.names.append($0) }
        let host = NSHostingView(rootView: sheet)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let field = try #require(Self.field(in: host))
        let deadline = ContinuousClock.now + .seconds(5)
        while field.currentEditor() == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        return (field, try #require(field.currentEditor() as? NSTextView))
    }

    private static func field(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { field(in: $0) }.first
    }

    /// Alerts of SwiftUI can hold only an ordinary field, which allows copying.
    @Test func namesAreNotTypedInAlert() {
        let entry = CatalogEntry(
            id: FileID(), parentID: nil, name: "Secret", kind: .folder, layout: nil, createdAt: Date(),
            modifiedAt: Date())
        #expect(!Prompt.rename(entry).isAlert)
        #expect(!Prompt.newFolder.isAlert)
    }

    @Test func nameIsSelectedButCannotBeCopied() async throws {
        let (field, editor) = try await openSheet(name: "Secret contract.pdf")
        #expect(field.stringValue == "Secret contract.pdf")
        #expect(editor is ProtectedFieldEditor)
        #expect(editor.selectedRange() == NSRange(location: 0, length: 19))
        let before = NSPasteboard.general.changeCount
        editor.copy(nil)
        editor.cut(nil)
        #expect(NSPasteboard.general.changeCount == before)
        #expect(editor.string == "Secret contract.pdf")
    }

    @Test func returnConfirmsTypedName() async throws {
        let (_, editor) = try await openSheet(name: "a.pdf")
        editor.insertText("Žluťoučký kůň.pdf", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(results.names == ["Žluťoučký kůň.pdf"])
    }

    @Test func returnWithoutNameDoesNothing() async throws {
        let (_, editor) = try await openSheet(name: "")
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(results.names.isEmpty)
    }

    @Test func escapeCancels() async throws {
        let (_, editor) = try await openSheet(name: "a.pdf")
        editor.insertText("b", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        #expect(results.names == [nil])
    }
}
#endif
