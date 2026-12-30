import Foundation

/// What the system shows outside the app while an upload goes on in the background. It is seen also on a locked device, so
/// it gets nothing but sizes.
public enum UploadTaskText {
    public static var title: LocalizedStringResource { .sync("Uploading to iCloud") }

    public static func subtitle(done: Int64, total: Int64) -> LocalizedStringResource {
        .sync("\(done, format: .vaultSize) of \(total, format: .vaultSize)")
    }
}
