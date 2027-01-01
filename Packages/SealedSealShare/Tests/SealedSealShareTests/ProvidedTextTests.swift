import Foundation
import SealedSealStorage
import Testing
import UniformTypeIdentifiers

@testable import SealedSealShare

/// Texts that other apps send next to a file or instead of it, through the real `NSItemProvider` up to the vault.
@MainActor @Suite(.timeLimit(.minutes(5))) struct ProvidedTextTests {
    private let place: TestPlace
    private static let temporaryPrefix = ".com.apple.Foundation.NSItemProvider."

    init() throws { place = try TestPlace() }

    /// Content without any file, for which the system makes a temporary one.
    private func content(_ type: UTType, _ data: Data = Data("caption".utf8), name: String? = nil) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) {
            $0(data, nil)
            return nil
        }
        provider.suggestedName = name
        return provider
    }

    private func file(_ name: String, _ type: UTType, _ text: String = "made up") throws -> NSItemProvider {
        let source = try place.makeSource(name, text)
        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) {
            $0(source, false, nil)
            return nil
        }
        return provider
    }

    /// What an app sends when it gives a string as an item of `type`.
    private func archived(_ object: NSObject & NSSecureCoding) throws -> Data {
        try NSKeyedArchiver.archivedData(withRootObject: object, requiringSecureCoding: true)
    }

    private func save(_ providers: [NSItemProvider]) async -> [ShareModel.File.State] {
        let prompt = FakePrompt(.success(place.vaultKey))
        let model = ShareModel(
            items: providers.map { ProvidedItem($0) }, container: place.container, capture: FakeCapture(),
            activity: FakeActivity()
        ) { _, _ in prompt }
        model.start()
        await model.waitUntilFinished()
        return model.files.map(\.state)
    }

    private func read(_ provider: NSItemProvider) async throws -> (name: String, data: Data) {
        let item = ProvidedItem(provider)
        let result = Box<(name: String, data: Data)?>(nil)
        try await item.withFile { _ in
        } _: { url in
            result.value = (item.savedName(delivered: url), try Data(contentsOf: url))
        }
        return try #require(result.value)
    }

    // MARK: Not stored

    @Test func textNextToFileIsNotStored() async throws {
        let states = await save([try file("a.jpg", .jpeg), content(.plainText)])
        #expect(states == [.saved, .failed(.notAFile)])
        #expect(try await place.takeOver() == ["a.jpg"])
    }

    @Test func textNextToSeveralFilesIsNotStored() async throws {
        let states = await save([
            try file("a.jpg", .jpeg), content(.plainText), try file("b.zip", .zip), try file("c.txt", .plainText),
        ])
        #expect(states == [.saved, .failed(.notAFile), .saved, .saved])
        #expect(try await place.takeOver() == ["a.jpg", "b.zip", "c.txt"])
    }

    @Test(arguments: [UTType.plainText, .text, .utf16PlainText])
    func onlyTextFails(type: UTType) async throws {
        let states = await save([content(type)])
        #expect(states == [.failed(.notAFile)])
        #expect(place.count(in: "ready") == 0 && place.count(in: "staging") == 0)
    }

    /// What OneDrive sends for a folder: a string with a link, whose file is an archive of that string and not its text.
    @Test(arguments: [nil, "Trip", "Trip.txt"]) func linkToSharedFolderIsNotStored(name: String?) async throws {
        let link = "https://example.com/f/made-up-folder" as NSString
        for type in [UTType.plainText, .text, .utf16PlainText] {
            let item = NSItemProvider(item: link, typeIdentifier: type.identifier)
            item.suggestedName = name
            let providers = [item, content(type, try archived(link), name: name)]
            #expect(await save(providers) == [.failed(.notAFile), .failed(.notAFile)], "\(type)")
        }
        // This type is never a file, so the sheet stops before it asks for Face ID.
        #expect(!ProvidedItem(content(.utf8PlainText, try archived(link), name: name)).isFile)
        #expect(place.count(in: "ready") == 0 && place.count(in: "staging") == 0)
    }

    /// A folder by its address, alone and with its type, and what an app may claim to be a file.
    @Test func folderIsNotStoredEvenInPart() async throws {
        let inside = try place.makeSource("inside.txt", "content")
        let folder = inside.deletingLastPathComponent()
        let typed = NSItemProvider(object: folder as NSURL)
        typed.registerFileRepresentation(forTypeIdentifier: UTType.folder.identifier, visibility: .all) {
            $0(folder, true, nil)
            return nil
        }
        let claimed = NSItemProvider()
        claimed.registerFileRepresentation(
            forTypeIdentifier: UTType.data.identifier, fileOptions: [.openInPlace], visibility: .all
        ) {
            $0(folder, true, nil)
            return nil
        }
        let providers = [NSItemProvider(object: folder as NSURL), typed, claimed, try file("a.zip", .zip)]
        #expect(await save(providers) == [.failed(.notAFile), .failed(.notAFile), .failed(.notAFile), .saved])
        #expect(place.count(in: "staging") == 0)
        #expect(try await place.takeOver() == ["a.zip"])
    }

    @Test func messageSaysWhatToDo() {
        let message = String(localized: FileProblem.notAFile.message)
        #expect(message.contains("choose Import") && message.contains("folder"))
        #expect(String(localized: ShareModel.StopReason.noFile.message) == message)
    }

    /// The owner would believe that the picture is safe.
    @Test(arguments: [nil, "IMG_1.jpeg"]) func textInsteadOfPictureFails(name: String?) async throws {
        let link = try #require(NSURL(string: "https://example.com/a"))
        for object in ["caption" as NSString, link] as [NSObject & NSSecureCoding] {
            let states = await save([content(.jpeg, try archived(object), name: name)])
            #expect(states == [.failed(.notAFile)])
        }
        #expect(place.count(in: "ready") == 0)
    }

    /// The address of the file is there, but the file is not.
    @Test func captionIsNotStoredForMissingFile() async throws {
        let missing = place.directory.appending(path: "missing.zip")
        let provider = NSItemProvider(object: missing as NSURL)
        provider.registerObject("caption" as NSString, visibility: .all)
        provider.suggestedName = "missing.zip"
        #expect(await save([provider]) == [.failed(.unreadable)])
        #expect(place.count(in: "ready") == 0)
    }

    // MARK: Stored

    /// One item with the address of a file and its caption.
    @Test(arguments: ["Archive.zip", "table.csv", "data.json", "a.qqq"])
    func fileIsReadInsteadOfItsCaption(file: String) async throws {
        for (type, name) in [
            (UTType.utf8PlainText, nil), (.utf8PlainText, file), (.plainText, nil), (.plainText, file),
        ] {
            let source = try place.makeSource(file, "content")
            let provider = content(type, name: name)
            provider.registerObject(source as NSURL, visibility: .all)
            let (saved, data) = try await read(provider)
            #expect(saved == file && data == Data("content".utf8))
        }
    }

    @Test func realTextFileIsStored() async throws {
        let source = try place.makeSource("Diary.txt", "content")
        let withAddress = content(.utf8PlainText, Data("content".utf8))
        withAddress.registerObject(source as NSURL, visibility: .all)
        let providers = [
            try file("Diary.txt", .plainText, "content"), try #require(NSItemProvider(contentsOf: source)), withAddress,
            // Without a file, but with a name somebody gave it.
            content(.plainText, Data("content".utf8), name: "Diary"),
        ]
        for provider in providers {
            let (name, data) = try await read(provider)
            #expect(name == "Diary.txt" && data == Data("content".utf8))
        }
    }

    /// An archive of anything else can be a document of another app.
    @Test func otherArchiveIsStored() async throws {
        let document = try archived(["a": "b"] as NSDictionary)
        #expect(try await read(content(.data, document, name: "a.qqq")).data == document)
    }

    @Test func fileWithoutNameGetsReadableOne() async throws {
        let picture = Data(repeating: 7, count: 5_000_000)
        #expect(
            await save([content(.jpeg, picture), content(.jpeg, picture), content(.zip)]) == [.saved, .saved, .saved])
        let names = try await place.takeOver()
        #expect(Set(names).count == 3)
        #expect(names.allSatisfy { !$0.contains("NSItemProvider") && !$0.hasPrefix(".") })
        #expect(names.count { $0.hasSuffix(".jpeg") } == 2 && names.count { $0.hasSuffix(".zip") } == 1)
    }

    @Test func temporaryNameIsNeverShown() throws {
        let day = try #require(
            Calendar(identifier: .gregorian).date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 12)))
        for (type, suffix, title) in [
            (UTType.jpeg, "jpeg", "Photo"), (.quickTimeMovie, "mov", "Video"), (.pdf, "pdf", "File"),
            (.zip, "zip", "File"),
        ] {
            let temporary = "\(Self.temporaryPrefix)a1B2c3.\(suffix)"
            for suggested in [nil, temporary] {
                let item = ProvidedItem(content(type, name: suggested))
                #expect(item.name == nil)
                let name = item.savedName(delivered: URL(filePath: "/tmp/\(temporary)"), on: day)
                #expect(name == "\(title) 2027-01-02.\(suffix)")
            }
        }
        // A file of an unknown type, for which the system has only an extension of its own.
        let unknown = ProvidedItem(content(.data))
        let name = unknown.savedName(delivered: URL(filePath: "/tmp/\(Self.temporaryPrefix)a1B2c3.tmp"), on: day)
        #expect(name == "File 2027-01-02")
    }
}
