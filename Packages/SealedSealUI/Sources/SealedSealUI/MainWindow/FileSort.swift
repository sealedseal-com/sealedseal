import Foundation
import UniformTypeIdentifiers

/// What a file without a viewer probably is, for its icon and the column with the type. Only by the extension: the
/// content is never read for it.
enum FileSort: CaseIterable {
    case picture, video, sound, archive, document, other

    init(forFilename name: String) {
        let own = (name as NSString).pathExtension.lowercased()
        let type = UTType(filenameExtension: own)
        let isOf = { (types: [UTType]) in types.contains { type?.conforms(to: $0) == true } }
        self =
            if isOf([.image]) {
                .picture
            } else if isOf([.audio]) {
                .sound
            } else if isOf([.audiovisualContent]) {
                .video
            } else if isOf([.compositeContent, .content]) || Self.oldDocuments.contains(own) {
                // Before the archives: some documents are archives too.
                .document
            } else if isOf([.archive]) {
                .archive
            } else {
                .other
            }
    }

    /// The system does not say that these are documents.
    private static let oldDocuments: Set = ["doc", "xls", "ppt"]

    var icon: String {
        switch self {
        case .picture: "photo"
        case .video: "play.rectangle"
        case .sound: "waveform"
        case .archive: "archivebox"
        case .document: "doc.text"
        case .other: "doc"
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .picture: .mainWindow("Picture")
        case .video: .mainWindow("Video")
        case .sound: .mainWindow("Sound")
        case .archive: .mainWindow("Archive")
        case .document: .mainWindow("Document")
        case .other: .mainWindow("File")
        }
    }
}
