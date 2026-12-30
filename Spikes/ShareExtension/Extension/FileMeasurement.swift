import AVFoundation
import Foundation
import ImageIO
import PDFKit
import SealedSealCore
import ShareSpikeKit
import Synchronization
import UniformTypeIdentifiers

/// Takes over one shared file, encrypts it as the vault does and throws the result away.
struct FileMeasurement: Sendable {
    private static let chunkSize = 4 << 20
    private static let thumbnailSide = 512

    /// One sealed chunk, overwritten by the next one and deleted at the end. Not in tmp, where copies made by the system
    /// are looked for.
    static let scratch = URL.cachesDirectory.appending(path: "scratch")

    let journal: RunJournal
    let key: VaultKey

    @MainActor
    func run(_ provider: NSItemProvider) async {
        let types = provider.registeredTypeIdentifiers
        // The types of the system are not private; a dynamic one would contain the extension of the file.
        let names = types.map { $0.hasPrefix("dyn.") ? "dyn" : $0 }.joined(separator: ", ")
        let known: [UTType] = [.movie, .image, .pdf, .text, .data]
        let type = known.lazy.compactMap { kind in types.first { UTType($0)?.conforms(to: kind) == true } }.first
        guard let type else { return journal.add(String(localized: "Unsupported types: \(names)")) }
        journal.add(String(localized: "Waiting for the file, types: \(names)"))
        let copy = await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
            let (start, date) = (ContinuousClock.now, Date())
            provider.loadInPlaceFileRepresentation(forTypeIdentifier: type) { url, isInPlace, error in
                let time = secondsText(seconds(since: start))
                guard let url else {
                    journal.add(String(localized: "The file was not delivered after \(time): \(errorCode(error))"))
                    return continuation.resume(returning: nil)
                }
                let place = FilePlace(
                    of: url, home: URL(filePath: NSHomeDirectory()), temporary: FileManager.default.temporaryDirectory
                ).rawValue
                journal.add(
                    isInPlace
                        ? String(localized: "Delivered IN PLACE after \(time), place: \(place)")
                        : String(localized: "Delivered as a COPY after \(time), place: \(place)"))
                // A copy may exist only until the end of this block, so everything happens here.
                read(url, requested: date)
                continuation.resume(returning: isInPlace ? nil : url)
            }
        }
        guard let copy else { return }
        for wait in [0, 3] {
            try? await Task.sleep(for: .seconds(wait))
            let exists = FileManager.default.fileExists(atPath: copy.path(percentEncoded: false))
            journal.add(
                exists
                    ? String(localized: "The copy STILL EXISTS \(wait) s after reading")
                    : String(localized: "The copy is gone \(wait) s after reading"))
            if !exists { return }
        }
    }

    private func read(_ url: URL, requested: Date) {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer { if isScoped { url.stopAccessingSecurityScopedResource() } }
        let start = ContinuousClock.now
        var problem: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, error: &problem) { url in
            let waited = secondsText(seconds(since: start))
            let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            let isOld = { (date: Date?) in date.map { $0 < requested } ?? false }
            let created = isOld(values?.creationDate) ? "✓" : "✗"
            let modified = isOld(values?.contentModificationDate) ? "✓" : "✗"
            journal.add(
                String(
                    localized: "Waited \(waited) for reading; original dates: created \(created), changed \(modified)"))
            do { try seal(url) } catch {
                journal.add(String(localized: "Encryption failed: \(errorCode(error))"))
            }
            thumbnail(of: url)
        }
        if let problem { journal.add(String(localized: "The file cannot be read: \(errorCode(problem))")) }
    }

    // MARK: Encryption

    private func seal(_ url: URL) throws {
        let scratch = Self.scratch
        defer { try? FileManager.default.removeItem(at: scratch) }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try Int(file.seekToEnd())
        try file.seek(toOffset: 0)
        journal.add(String(localized: "Encrypting \(megabytes(size))"))
        let id = FileID()
        let cipher = ChunkCipher(key: key.fileKey(for: id), fileID: id)
        let (start, peak) = (ContinuousClock.now, MemoryPeak())
        defer {
            let top = megabytes(peak.stop())
            let time = secondsText(seconds(since: start))
            journal.add(String(localized: "Encryption ended after \(time), memory peak \(top)"))
        }
        var (offset, index) = (0, UInt64(0))
        repeat {
            try autoreleasepool {
                let chunk = try file.read(upToCount: Self.chunkSize) ?? Data()
                guard !chunk.isEmpty || size == 0 else { throw CocoaError(.fileReadCorruptFile) }
                offset += chunk.count
                try cipher.seal(chunk, index: index, isFinal: offset >= size).write(to: scratch)
                index += 1
            }
        } while offset < size
    }

    // MARK: Thumbnail

    /// The same ways of decoding as `SystemThumbnailRenderer` of the storage. The line before it matters most: when the
    /// system ends the extension for its memory, it is the last one.
    private func thumbnail(of url: URL) {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType ?? .data
        guard type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .pdf) else { return }
        let memory = MemoryUse.now()
        let size = type.conforms(to: .image) ? Self.megapixels(url) : ""
        let (used, available) = (megabytes(memory.used), megabytes(memory.available))
        journal.add(String(localized: "Thumbnail \(size) starts, memory used \(used), available \(available)"))
        let (start, peak) = (ContinuousClock.now, MemoryPeak())
        let isMade =
            if type.conforms(to: .image) {
                autoreleasepool { Self.photo(url) != nil }
            } else if type.conforms(to: .pdf) {
                autoreleasepool { Self.firstPage(url) }
            } else {
                Self.videoFrame(url)
            }
        let (time, top) = (secondsText(seconds(since: start)), megabytes(peak.stop()))
        journal.add(
            isMade
                ? String(localized: "Thumbnail made in \(time), memory peak \(top)")
                : String(localized: "Thumbnail could not be made, \(time), memory peak \(top)"))
    }

    private static func megapixels(_ url: URL) -> String {
        guard let image = CGImageSourceCreateWithURL(url as CFURL, nil),
            let values = CGImageSourceCopyPropertiesAtIndex(image, CGImageSourceGetPrimaryImageIndex(image), nil)
                as? [CFString: Any],
            let width = values[kCGImagePropertyPixelWidth] as? Int,
            let height = values[kCGImagePropertyPixelHeight] as? Int
        else { return "" }
        return String(format: "%.0f Mpx", Double(width * height) / 1_000_000)
    }

    private static func photo(_ url: URL) -> CGImage? {
        let source = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let image = CGImageSourceCreateWithURL(url as CFURL, source) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailSide,
            kCGImageSourceShouldCache: false,
        ]
        return CGImageSourceCreateThumbnailAtIndex(
            image, CGImageSourceGetPrimaryImageIndex(image), options as CFDictionary)
    }

    private static func firstPage(_ url: URL) -> Bool {
        guard let page = PDFDocument(url: url)?.page(at: 0), let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: thumbnailSide, height: thumbnailSide, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return false }
        let size = page.bounds(for: .cropBox).size
        let scale = CGFloat(thumbnailSide) / max(size.width, size.height, 1)
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: context)
        return context.makeImage() != nil
    }

    /// Blocks its thread, which belongs to the item provider and not to Swift.
    private static func videoFrame(_ url: URL) -> Bool {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: thumbnailSide, height: thumbnailSide)
        let result = Mutex(false)
        let done = DispatchSemaphore(value: 0)
        generator.generateCGImageAsynchronously(for: CMTime(value: 1, timescale: 1)) { image, _, _ in
            result.withLock { $0 = image != nil }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 30)
        return result.withLock { $0 }
    }
}
