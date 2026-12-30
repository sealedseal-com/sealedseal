#if os(macOS)
import Foundation
import SealedSealCore

@testable import SealedSealStorage

/// What a process wrote while it made thumbnails. Never contains the content of a file.
struct RenderingWrites: Codable, CustomStringConvertible {
    struct File: Codable {
        /// Without the name of the user and the random directory of the system.
        let path: String
        let size: Int64
    }

    /// The name of the made-up source, or `control`.
    let source: String
    /// As the system counts them, also through a memory-mapped file.
    let bytes: UInt64
    /// Files opened for writing meanwhile and left open.
    let files: [File]

    var description: String {
        "\(source), \(bytes) bytes, open files: "
            + files.map { "\($0.path) (\($0.size) bytes)" }.joined(separator: ", ")
    }

    /// A write made on purpose at the end, so that zero bytes prove something.
    static let control = "control"
    private static let mark = "RenderingWrites:"

    /// Makes the thumbnails one after another and reports each to the standard error output, from which `all(in:)`
    /// reads it. To be called in a process of its own, because it counts what the whole process writes.
    static func report(rendering paths: [String]) async throws {
        var all: [RenderingWrites] = []
        for path in paths {
            let source = URL(filePath: path)
            let name = source.lastPathComponent
            guard let kind = CatalogCipher.kind(forFilename: name) else { throw StorageError.unsupportedType }
            all.append(
                try await measure(name) {
                    let data = await SystemThumbnailRenderer().render(source, named: name, kind: kind)
                    // Without a picture nothing would be proved.
                    if data == nil { throw StorageError.sourceUnreadable }
                })
        }
        all.append(
            try await measure(control) { try Data(count: 10_000).write(to: URL(filePath: paths[0] + ".copy")) })
        let line = Data("\n\(mark)".utf8) + (try JSONEncoder().encode(all)) + Data("\n".utf8)
        try FileHandle.standardError.write(contentsOf: line)
    }

    static func all(in output: [UInt8]) -> [RenderingWrites] {
        let lines = String(bytes: output, encoding: .utf8)?.split(separator: "\n") ?? []
        guard let line = lines.first(where: { $0.hasPrefix(mark) }) else { return [] }
        return (try? JSONDecoder().decode([Self].self, from: Data(line.dropFirst(mark.count).utf8))) ?? []
    }

    private static func measure(_ source: String, _ work: () async throws -> Void) async throws -> RenderingWrites {
        let filesBefore = Set(openFiles().map(\.path))
        let before = try writtenBytes()
        try await work()
        return RenderingWrites(
            source: source, bytes: try writtenBytes() - before,
            files: openFiles().filter { !filesBefore.contains($0.path) })
    }

    private static func writtenBytes() throws -> UInt64 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { throw StorageError(errno: errno) }
        return info.ri_logical_writes
    }

    /// Regular files this process has open for writing.
    private static func openFiles() -> [File] {
        (0..<getdtablesize()).compactMap { descriptor in
            let flags = fcntl(descriptor, F_GETFL)
            var info = stat()
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard flags != -1, flags & O_ACCMODE != O_RDONLY, fstat(descriptor, &info) == 0,
                info.st_mode & S_IFMT == S_IFREG, fcntl(descriptor, F_GETPATH, &path) != -1
            else { return nil }
            let bytes = path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            return File(path: anonymous(String(bytes: bytes, encoding: .utf8) ?? "?"), size: Int64(info.st_size))
        }
    }

    /// `/private/var/folders/xx/yyyy/C/a` is `C/a` and the home directory is `~`.
    private static func anonymous(_ path: String) -> String {
        path.replacing(/^(\/private)?\/var\/folders\/[^\/]+\/[^\/]+\//, with: "")
            .replacing(NSHomeDirectory(), with: "~")
    }
}
#endif
