import Foundation
import SealedSealCore
import UniformTypeIdentifiers

/// The name for the vault of a file the system has delivered through an `NSItemProvider`.
public enum DeliveredName {
    /// It has an extension that says what was really delivered. When nothing of `suggested` can be used, it is the name
    /// of the delivered file, and without one the kind of the file and `date`. The vault accepts whatever this returns.
    ///
    /// - Parameters:
    ///   - typeExtension: The usual one of the type, `nil` when it has none.
    ///   - usesOriginal: Whether the name of the delivered file can be the one the user knows.
    public static func name(
        suggested: String?, typeExtension: String?, delivered: URL, usesOriginal: Bool = true, on date: Date = .now,
        title: (EntryKind?) -> String
    ) -> String {
        let isTemporary = isTemporary(delivered.lastPathComponent)
        let original = isTemporary || !usesOriginal ? nil : delivered.lastPathComponent
        // The system calls a file of a type without an extension "tmp".
        let own = isTemporary && delivered.pathExtension == "tmp" ? "" : delivered.pathExtension
        // An extension with a viewer goes first, the usual one of the type before a rare one of the file.
        let known = [own, typeExtension ?? ""].first(where: hasViewer) ?? (own.isEmpty ? typeExtension : own)
        return [suggested, original].lazy.compactMap { $0.flatMap { acceptedName($0, extension: known) } }.first
            ?? newName(extension: known ?? "", on: date, title: title)
    }

    /// The name of a file the system makes when the other app gives only content, without a file and without a name. Its
    /// copy of a file with a name is in a folder called so.
    public static func isTemporary(_ name: String) -> Bool {
        name.hasPrefix(".com.apple.Foundation.NSItemProvider.")
    }

    private static func newName(extension known: String, on date: Date, title: (EntryKind?) -> String) -> String {
        let suffix = known.isEmpty ? "" : ".\(known)"
        let day = date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
        return "\(title(FileType(forFilename: "a\(suffix)")?.kind)) \(day)\(suffix)"
    }

    private static func hasViewer(_ fileExtension: String) -> Bool {
        FileType(forFilename: "a.\(fileExtension)") != nil
    }

    /// Every name goes through here, so the vault accepts whatever this returns. `nil` when nothing is left of it.
    /// Without `known` the name keeps what it has.
    private static func acceptedName(_ name: String, extension known: String?) -> String? {
        guard !name.unicodeScalars.contains(where: { $0 == "/" || $0 == "\0" }) else { return nil }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let known = known ?? (name as NSString).pathExtension
        // Not `pathExtension`, which finds none in a name that is only an extension.
        let dot = name.lastIndex(of: ".")
        let own = dot.map { String(name[name.index(after: $0)...]) } ?? ""
        let isSameType =
            own.lowercased() == known.lowercased()
            || UTType(filenameExtension: own) == UTType(filenameExtension: known)
        // Only an extension is replaced, not a part of the name after a dot.
        let base = if let dot, isSameType || hasViewer(own) { name[..<dot] } else { name[...] }
        guard base.contains(where: { $0 != "." && !$0.isWhitespace }) else { return nil }

        let keepsOwn = isSameType && (hasViewer(own) || !hasViewer(known))
        let suffix = known.isEmpty ? "" : ".\(keepsOwn ? own : known)"
        // The limit of the vault is in bytes, but only whole characters are left out.
        var short = base.prefix(255)
        while !short.isEmpty, short.utf8.count + suffix.utf8.count > 255 { short.removeLast() }
        return short.isEmpty ? nil : short + suffix
    }
}
