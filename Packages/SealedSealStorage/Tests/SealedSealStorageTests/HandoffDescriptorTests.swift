import Foundation
import Testing

@testable import SealedSealStorage

@Suite struct HandoffDescriptorTests {
    private let handoff: TestHandoff

    init() throws { handoff = try TestHandoff() }

    @Test func isReplacedAndRemoved() throws {
        let container = handoff.container
        #expect(HandoffDescriptor.read(from: container) == nil)
        for isOn in [true, false] {
            let descriptor = HandoffDescriptor(vaultID: handoff.vaultID, isBiometricsOn: isOn)
            try descriptor.write(to: container)
            #expect(HandoffDescriptor.read(from: container) == descriptor)
        }
        #expect(try container.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        for _ in 0..<2 { try HandoffDescriptor.remove(from: container) }
        #expect(try PosixFileSystem().names(in: container).isEmpty)
    }

    /// Both processes come from one app, so another version means a description from before an update.
    @Test func unknownVersionIsLikeNone() throws {
        try HandoffDescriptor(vaultID: handoff.vaultID, isBiometricsOn: true).write(to: handoff.container)
        let file = handoff.container.appending(path: "vault.json")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("\"version\":1"))
        for other in [text.replacing("\"version\":1", with: "\"version\":2"), String(text.dropLast())] {
            try Data(other.utf8).write(to: file)
            #expect(HandoffDescriptor.read(from: handoff.container) == nil)
        }
    }
}
