import Foundation

/// What the system shows outside the app while an upload goes on in the background. It is seen also on a locked device, so
/// it gets nothing but sizes.
public enum UploadTaskText {
    public static var title: LocalizedStringResource { .sync("Uploading to iCloud") }

    public static func subtitle(done: Int64, total: Int64) -> LocalizedStringResource {
        .sync("\(done, format: .vaultSize) of \(total, format: .vaultSize)")
    }

    /// Inside the app, after the system has got a large upload.
    static var hintTitle: LocalizedStringResource { .sync("The upload goes on without the app") }
    static var hint: [LocalizedStringResource] {
        [
            .sync("You can leave SealedSeal and lock the device, the system goes on with the upload."),
            .sync("Your other devices may get the files only after you open and unlock SealedSeal here again."),
        ]
    }
}
