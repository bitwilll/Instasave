import AppKit
import AVKit

/// AppKit's own player view, made here so that no SwiftUI file imports AVKit.
///
/// SwiftUI's `VideoPlayer` (the AVKit/SwiftUI overlay) aborts the app on this macOS the moment a
/// video is shown ("failed to demangle superclass of VideoPlayerView"). Importing AVKit next to
/// SwiftUI pulls that overlay in, so the player view is created in this AppKit-only file and
/// SwiftUI only ever sees it as a plain `NSView`.
@MainActor
enum PlayerHost {
    static func makeView() -> NSView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        view.allowsPictureInPicturePlayback = false
        view.updatesNowPlayingInfoCenter = false
        return view
    }

    static func setPlayer(_ player: AVPlayer?, on view: NSView) {
        guard let view = view as? AVPlayerView, view.player !== player else { return }
        view.player?.pause()
        view.player = player
    }
}
