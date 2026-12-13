import SwiftUI
import AVFoundation
import Combine

/// AppKit's player view with the standard controls. See `PlayerHost` for why this is not
/// SwiftUI's `VideoPlayer`.
struct MoviePlayer: NSViewRepresentable {
    let player: AVPlayer?

    func makeNSView(context: Context) -> NSView {
        let view = PlayerHost.makeView()
        PlayerHost.setPlayer(player, on: view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        PlayerHost.setPlayer(player, on: view)
    }

    static func dismantleNSView(_ view: NSView, coordinator: ()) {
        PlayerHost.setPlayer(nil, on: view)
    }
}

/// A video, from a file on the Mac or streamed from Instagram, that starts playing when shown.
/// If it cannot be played, it says so (and offers the post on Instagram) instead of staying blank.
struct VideoPane: View {
    let url: URL
    /// The post on Instagram, offered when the video cannot be played here.
    var link: URL?
    @State private var player: AVPlayer?
    @State private var problem: String?

    var body: some View {
        ZStack {
            MoviePlayer(player: player)
            if let problem {
                VStack(spacing: 10) {
                    Image(systemName: "play.slash")
                        .font(.largeTitle)
                    Text("This video can't be played here")
                        .font(.headline)
                    Text(problem)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(0.7))
                    if let link {
                        Link("Open on Instagram", destination: link)
                    }
                }
                .foregroundStyle(.white)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.black)
            }
        }
        .task(id: url) {
            problem = nil
            let item = AVPlayerItem(url: url)
            let next = AVPlayer(playerItem: item)
            player = next
            next.play()
            for await status in item.publisher(for: \.status).values where status == .failed {
                problem = item.error?.localizedDescription ?? "The video could not be loaded."
            }
        }
        .onDisappear { player?.pause() }
    }
}
