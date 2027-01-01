import AVFoundation
import SwiftUI

/// Reads one frame of a video the same way as the player, so nothing of it is written to disk.
enum VideoFrame {
    static let maximumSide = 512

    /// The frame shown at `time`. Before the first frame it is the first one and after the end the last one, as in the
    /// player. A loader of its own, because an error here must not close the viewer.
    static func image(at time: CMTime, of reader: any ContentReader) async -> CGImage? {
        let loader = VideoLoader(reader: reader, onDamage: { _ in }, onFailure: { _ in })
        // Also keeps it until the end; the asset does not.
        defer { loader.close() }
        let asset = loader.makeAsset()
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
            let range = try? await track.load(.timeRange)
        else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maximumSide, height: maximumSide)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let last = range.end - CMTime(value: 1, timescale: 600)
        return try? await generator.image(at: max(range.start, min(time, last))).image
    }
}

/// What the button does, and whether it can now.
struct ThumbnailAction {
    var isEnabled = false
    var run: () -> Void = {}
}

struct ThumbnailButton: View {
    let action: ThumbnailAction
    /// Makes the picture of the folder instead of the thumbnail of the file.
    var isForFolder = false
    var onUse: () -> Void = {}

    static let folderIcon = "plus.rectangle.on.folder"

    var body: some View {
        IconButton(
            icon: isForFolder ? Self.folderIcon : "photo.badge.checkmark",
            title: isForFolder ? .viewers("Use as Folder Picture") : .viewers("Use as Thumbnail")
        ) {
            action.run()
            onUse()
        }
        .disabled(!action.isEnabled)
    }
}

/// Over the picture, also in full screen, where it stays under the buttons.
struct ThumbnailNoticeView: View {
    let model: ViewerModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let notice = model.thumbnailNotice {
                Label {
                    Text(notice.text)
                } icon: {
                    Image(systemName: notice.isSuccess ? "checkmark" : "exclamationmark.triangle")
                }
                .font(Theme.Fonts.body)
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.black.opacity(0.75), in: Capsule())
                .padding(.horizontal, 16)
                .transition(.opacity)
            }
        }
        .padding(.top, model.isFullScreen ? 64 : 16)
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: model.thumbnailNotice)
        .onChange(of: model.thumbnailNotice) {
            guard let notice = model.thumbnailNotice else { return }
            AccessibilityNotification.Announcement(String(localized: notice.text)).post()
        }
    }
}

extension ViewerModel.ThumbnailNotice {
    var text: LocalizedStringResource {
        switch self {
        case .saved: .viewers("The thumbnail was changed.")
        case .failed: .viewers("The thumbnail could not be changed. Try again.")
        case .folderSaved: .viewers("The folder picture was changed.")
        case .folderFailed: .viewers("The folder picture could not be changed. Try again.")
        }
    }

    var isSuccess: Bool { self == .saved || self == .folderSaved }
}
