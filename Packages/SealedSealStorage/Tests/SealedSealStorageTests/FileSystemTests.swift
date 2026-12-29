import Foundation
import Testing

@testable import SealedSealStorage

@Suite struct FileSystemTests {
    private let directory: TemporaryDirectory
    private let fileSystem = PosixFileSystem()

    init() throws {
        directory = try TemporaryDirectory()
    }

    @Test func removesDirectoryWithEverythingInIt() throws {
        let root = url("root")
        for path in ["root", "root/a", "root/a/b", "root/empty"] { try fileSystem.createDirectory(url(path)) }
        for path in ["root/1", "root/.hidden", "root/a/2", "root/a/b/žluťoučký kůň"] {
            try fileSystem.write(Data("x".utf8), to: url(path))
        }
        for number in 0..<2000 { try Data().write(to: url("root/a/b/\(number)")) }
        try fileSystem.write(Data("x".utf8), to: url("root2"))
        try fileSystem.remove(root)
        #expect(try fileSystem.names(in: directory.url) == ["root2"])
        try fileSystem.remove(url("root2"))
        #expect(try fileSystem.names(in: directory.url).isEmpty)
    }

    @Test func removingMissingItemIsNotAnError() throws {
        try fileSystem.remove(url("missing"))
        try fileSystem.remove(url("missing/inner"))
    }

    @Test func removesSymbolicLinksButNotTheirTargets() throws {
        for path in ["target", "root"] { try fileSystem.createDirectory(url(path)) }
        try fileSystem.write(Data("x".utf8), to: url("target/kept"))
        try link("root/directory", to: url("target").path)
        try link("root/file", to: url("target/kept").path)
        try link("root/dangling", to: "/nonexistent")
        try link("link", to: url("target").path)
        try fileSystem.remove(url("root"))
        try fileSystem.remove(url("link"))
        #expect(try fileSystem.names(in: directory.url) == ["target"])
        #expect(try fileSystem.names(in: url("target")) == ["kept"])
    }

    @Test func failedRemovalKeepsErrorCode() throws {
        for path in ["root", "root/locked"] { try fileSystem.createDirectory(url(path)) }
        try fileSystem.write(Data("x".utf8), to: url("root/locked/file"))
        defer { chmod(url("root/locked").path, 0o700) }
        // Its content cannot be removed, and then not even listed.
        for mode in [0o500, 0o000] as [mode_t] {
            #expect(chmod(url("root/locked").path, mode) == 0)
            #expect(throws: StorageError.io(errno: EACCES)) { try fileSystem.remove(url("root")) }
        }
        #expect(chmod(url("root/locked").path, 0o700) == 0)
        #expect(try fileSystem.names(in: url("root/locked")) == ["file"])
        #expect(throws: StorageError.io(errno: ENOTDIR)) { try fileSystem.remove(url("root/locked/file/inner")) }
    }

    private func url(_ path: String) -> URL { directory.url.appending(path: path) }

    private func link(_ path: String, to target: String) throws {
        try FileManager.default.createSymbolicLink(atPath: url(path).path, withDestinationPath: target)
    }
}
