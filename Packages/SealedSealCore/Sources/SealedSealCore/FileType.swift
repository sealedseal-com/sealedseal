import Foundation
import UniformTypeIdentifiers

/// A type of files the vault accepts. `all` is the only list of them in the code; the activation rule of the share
/// extension, the texts about unsupported files and the specification repeat it, and tests compare the first two.
public struct FileType: Sendable {
    /// As the system calls it.
    public let contentType: UTType
    /// In lower case. The first one is the usual one.
    public let extensions: [String]
    public let kind: EntryKind

    public static let all = [
        FileType(contentType: .jpeg, extensions: ["jpg", "jpeg"], kind: .photo),
        FileType(contentType: .png, extensions: ["png"], kind: .photo),
        FileType(contentType: .heic, extensions: ["heic"], kind: .photo),
        FileType(contentType: .heif, extensions: ["heif", "hif"], kind: .photo),
        FileType(contentType: .webP, extensions: ["webp"], kind: .photo),
        FileType(contentType: .mpeg4Movie, extensions: ["mp4"], kind: .video),
        FileType(
            contentType: UTType(importedAs: "com.apple.m4v-video", conformingTo: .mpeg4Movie), extensions: ["m4v"],
            kind: .video),
        FileType(contentType: .quickTimeMovie, extensions: ["mov"], kind: .video),
        FileType(contentType: .pdf, extensions: ["pdf"], kind: .pdf),
        FileType(contentType: .plainText, extensions: ["txt"], kind: .text),
    ]
}
