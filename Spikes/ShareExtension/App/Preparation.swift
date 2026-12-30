import Foundation
import ShareSpikeKit
import UIKit
import UniformTypeIdentifiers

/// Makes the key and the made-up files.
enum Preparation {
    private static let documents = URL.documentsDirectory

    @concurrent
    static func run() async {
        let journal = SharedItems.journal(String(localized: "Preparation"))
        let status = SpikeKey.create()
        journal.add(
            status == errSecSuccess
                ? String(localized: "Made-up key stored in the Keychain")
                : String(localized: "The key was not stored, status \(String(status))"))
        if let hash = SpikeKey.enrollmentHash() {
            _ = SharedItems.save(hash, as: "app", in: SharedItems.enrollment)
        }
        do {
            try makeFiles()
            journal.add(String(localized: "Made-up files are ready"))
        } catch {
            journal.add(String(localized: "Preparation failed: \(errorCode(error))"))
        }
        journal.finish()
    }

    /// Everything the spike has made. Items of the Keychain would stay even after the app is deleted.
    static func deleteEverything() {
        SpikeKey.delete()
        SharedItems.deleteAll()
        let files = try? FileManager.default.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil)
        for file in files ?? [] { try? FileManager.default.removeItem(at: file) }
    }

    // MARK: Files

    private static func makeFiles() throws {
        let photos = [("photo-12.heic", 4032, 3024), ("photo-24.heic", 5712, 4284), ("photo-48.heic", 8064, 6048)]
        for (name, width, height) in photos {
            try autoreleasepool { try makePhoto(at: documents.appending(path: name), width: width, height: height) }
        }
        let page = CGRect(x: 0, y: 0, width: 595, height: 842)
        try UIGraphicsPDFRenderer(bounds: page).writePDF(to: documents.appending(path: "document.pdf")) { context in
            for number in 1...20 {
                context.beginPage()
                ("Made-up page \(number)" as NSString).draw(at: CGPoint(x: 60, y: 60))
            }
        }
        try Data("Made-up text\n".utf8).write(to: documents.appending(path: "text.txt"))
        // Not a playable video. Only its size and its type matter.
        try writeNoise(to: documents.appending(path: "large-2GB.mov"), megabytes: 2048)
        // An old date shows whether the extension gets the original one.
        let old = Date(timeIntervalSince1970: 1_577_836_800)
        for file in try FileManager.default.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil) {
            try FileManager.default.setAttributes(
                [.creationDate: old, .modificationDate: old], ofItemAtPath: file.path(percentEncoded: false))
        }
    }

    private static func makePhoto(at url: URL, width: Int, height: Int) throws {
        guard let space = CGColorSpace(name: CGColorSpace.displayP3),
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        for _ in 0..<4000 {
            context.setFillColor(red: .random(in: 0...1), green: .random(in: 0...1), blue: .random(in: 0...1), alpha: 1)
            context.fillEllipse(
                in: CGRect(
                    x: .random(in: 0..<width), y: .random(in: 0..<height), width: .random(in: 20...600),
                    height: .random(in: 20...600)))
        }
        guard let image = context.makeImage(),
            let target = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func writeNoise(to url: URL, megabytes: Int) throws {
        var generator = SystemRandomNumberGenerator()
        let block = Data((0..<(1 << 19)).flatMap { _ in withUnsafeBytes(of: generator.next()) { Array($0) } })
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        for _ in 0..<(megabytes / 4) { try file.write(contentsOf: block) }
    }
}
