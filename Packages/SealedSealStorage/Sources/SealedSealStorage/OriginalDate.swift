import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import SealedSealCore

/// The date a photo, video or document carries in itself.
///
/// The system frameworks read the source in place and only the parts they need. Whatever is missing, damaged or
/// makes no sense is `nil`, never an error.
enum OriginalDate {
    /// `name` is the one the file gets in the vault; the source itself may have any extension.
    @concurrent
    static func read(from source: URL, named name: String, kind: EntryKind, now: Date) async -> Date? {
        let date: Date? =
            switch kind {
            case .photo: photoDate(of: source)
            case .video: await videoDate(of: source, named: name)
            case .pdf: documentDate(of: source)
            case .text, .folder: nil
            }
        guard let date, isPlausible(date, now: now) else { return nil }
        return date
    }

    /// Refuses the values programs store instead of an unknown date.
    static func isPlausible(_ date: Date, now: Date) -> Bool {
        let day: TimeInterval = 86_400
        // Year 1800; the original of a scanned photo may be old, but not older than photography.
        let earliest = Date(timeIntervalSince1970: -5_364_662_400)
        // Zero in QuickTime, in the year 1904, and in Unix. It may have been stored as a local time.
        let zeros = [-2_082_844_800, 0].map(Date.init(timeIntervalSince1970:))
        // The clock of the camera or the time zone may be a bit off.
        guard date >= earliest, date <= now + day else { return false }
        return !zeros.contains { abs(date.timeIntervalSince($0)) < day }
    }

    // MARK: Photos

    private static func photoDate(of source: URL) -> Date? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let image = CGImageSourceCreateWithURL(source as CFURL, options),
            let properties = CGImageSourceCopyPropertiesAtIndex(
                image, CGImageSourceGetPrimaryImageIndex(image), options) as? [CFString: Any],
            let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
            let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String
        else { return nil }
        let offset = exif[kCGImagePropertyExifOffsetTimeOriginal] as? String
        return photoDate(text, offset: offset, timeZone: .current)
    }

    /// `text` is `2020:09:13 12:26:40` and `offset` `+02:00`. Without a usable offset the time is in `timeZone`.
    static func photoDate(_ text: String, offset: String?, timeZone: TimeZone) -> Date? {
        let format = /(\d{4}):(\d\d):(\d\d) (\d\d):(\d\d):(\d\d)/.asciiOnlyDigits()
        guard let match = trimmed(text).wholeMatch(of: format) else { return nil }
        let fields = [match.1, match.2, match.3, match.4, match.5, match.6]
        let zone = offset.flatMap { trimmed($0).wholeMatch(of: /([+-])(\d\d):(\d\d)/.asciiOnlyDigits()) }.flatMap {
            fixedZone(sign: $0.1, hours: $0.2, minutes: $0.3)
        }
        return date(fields.compactMap { Int($0) }, in: zone ?? timeZone)
    }

    // MARK: Videos

    private static func videoDate(of source: URL, named name: String) async -> Date? {
        let isMP4 = (name as NSString).pathExtension.lowercased() == "mp4"
        let asset = AVURLAsset(
            url: source,
            options: [
                // Otherwise the extension of the source decides.
                AVURLAssetOverrideMIMETypeKey: isMP4 ? "video/mp4" : "video/quicktime",
                // A movie can refer to other files and servers.
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
            ])
        return try? await asset.load(.creationDate)?.load(.dateValue)
    }

    // MARK: Documents

    private static func documentDate(of source: URL) -> Date? {
        guard let document = CGPDFDocument(source as CFURL) else { return nil }
        // The dictionary and the string belong to the document and do not keep it alive.
        let text = withExtendedLifetime(document) { () -> CFString? in
            var value: CGPDFStringRef?
            guard let info = document.info, CGPDFDictionaryGetString(info, "CreationDate", &value), let value
            else { return nil }
            return CGPDFStringCopyTextString(value)
        }
        guard let text else { return nil }
        return documentDate(text as String, timeZone: .current)
    }

    /// `text` is `D:20200913142640+02'00'`, where everything after the year may be missing. Without an offset the time
    /// is in `timeZone`. Not `CGPDFStringCopyDate`, which turns a 13th month into a date of the next year.
    static func documentDate(_ text: String, timeZone: TimeZone) -> Date? {
        let format = /(?:D:)?(\d{4})(\d\d)?(\d\d)?(\d\d)?(\d\d)?(\d\d)?(?:([Z+-])(?:(\d\d)'?(?:(\d\d)'?)?)?)?/
            .asciiOnlyDigits()
        guard let match = trimmed(text).wholeMatch(of: format) else { return nil }
        let fields = [match.1, match.2, match.3, match.4, match.5, match.6]
        let zone = match.7.flatMap { sign in
            sign == "Z" ? .gmt : fixedZone(sign: sign, hours: match.8 ?? "", minutes: match.9 ?? "00")
        }
        return date(fields.compactMap { $0.flatMap { Int($0) } }, in: zone ?? timeZone)
    }

    // MARK: Parts of a date

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
    }

    private static func fixedZone(sign: Substring, hours: Substring, minutes: Substring) -> TimeZone? {
        guard let hours = Int(hours), let minutes = Int(minutes), hours <= 14, minutes < 60 else { return nil }
        return TimeZone(secondsFromGMT: (sign == "-" ? -1 : 1) * (hours * 3600 + minutes * 60))
    }

    /// `fields` are the year, month, day, hour, minute and second; what is missing at the end is the lowest value.
    private static func date(_ fields: [Int], in timeZone: TimeZone) -> Date? {
        let fields = fields + [0, 1, 1, 0, 0, 0].dropFirst(fields.count)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let components = DateComponents(
            year: fields[0], month: fields[1], day: fields[2], hour: fields[3], minute: fields[4], second: fields[5])
        // Checked in GMT, because in another zone an hour is skipped when summer time starts.
        guard fields[0] > 0, components.isValidDate(in: calendar) else { return nil }
        calendar.timeZone = timeZone
        return calendar.date(from: components)
    }
}
