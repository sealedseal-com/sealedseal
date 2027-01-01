import Foundation
import SealedSealCore
import Testing
import UniformTypeIdentifiers

@testable import SealedSealUI
@testable import SealedSealVault

/// A large video from Photos in the real storage.
@Suite(.timeLimit(.minutes(5))) struct PhotoStorageTests {
    private let place = TemporaryPlace()

    /// Different in every part, so that a wrong order or a missing part is noticed.
    private func makeVideo(megabytes: Int) throws -> URL {
        let url = place.directory.appending(path: "made-up.mov")
        #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        for part in 0..<megabytes { try file.write(contentsOf: Data(repeating: UInt8(part), count: 1_000_000)) }
        return url
    }

    @Test func largeVideoIsStoredInPartsUnderItsName() async throws {
        let service = StoredVaultService(root: place.root, hasher: FastHasher())
        _ = try await service.createVault(password: "made-up password")
        let source = try makeVideo(megabytes: 50)
        let provider = NSItemProvider()
        provider.suggestedName = "IMG_0002"
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.quickTimeMovie.identifier, fileOptions: [], visibility: .all
        ) {
            $0(source, false, nil); return nil
        }

        let entry = try await PickedPhoto(provider).store(in: service, folder: nil) { _ in }
        #expect(entry.name == "IMG_0002.mov" && entry.kind == .video)
        #expect((entry.layout?.chunkCount ?? 0) > 1)
        let reader = try await service.openContent(entry.id)
        #expect(reader.length == 50_000_000)
        for part in 0..<50 {
            let start = Int64(part) * 1_000_000
            let data = try await reader.read(start..<(start + 1_000_000))
            #expect(data == Data(repeating: UInt8(part), count: 1_000_000))
        }
    }
}
