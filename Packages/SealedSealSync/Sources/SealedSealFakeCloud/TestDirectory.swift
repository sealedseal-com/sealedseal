import Foundation

package extension FileManager {
    /// Where tests create files: the directory of this run from `scripts/safetest.sh`, which removes it also after a crash.
    /// Foundation ignores `TMPDIR`; without it, as in Xcode, this is the usual temporary directory.
    var testDirectory: URL {
        // swiftlint:disable:next temporary_directory_in_tests
        guard let path = ProcessInfo.processInfo.environment["TMPDIR"] else { return temporaryDirectory }
        return URL(filePath: path, directoryHint: .isDirectory)
    }
}
