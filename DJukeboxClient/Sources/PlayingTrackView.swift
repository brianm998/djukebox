import SwiftUI

// shows the currently playing track with a progress bar
public struct PlayingTrackView: View {
    var trackFetcher: TrackFetcher

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }

    public var body: some View {
        return VStack {
            if let problem = trackFetcher.playbackProblem {
                Label(problem.message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(Color.orange)
            }
            ZStack(alignment: .leading) {
                if trackFetcher.currentTrack != nil {
                    PlayingProgressBar(trackFetcher: trackFetcher)
                        .frame(maxWidth: .infinity, maxHeight: 40)
                }
                PlayingTrackText(trackFetcher: trackFetcher)
                    .id(trackFetcher.queueSession)
            }
        }
    }
}

struct NowPlayingMotion {
    private(set) var hasShownSong = false

    static func key(for track: AudioTrack?) -> String? { track?.SHA1 }

    mutating func didShow(_ key: String?) {
        if key != nil { hasShownSong = true }
    }
}

private struct PlayingTrackText: View {
    let trackFetcher: TrackFetcher
    @Environment(\.motion) private var motion
    @State private var playback = NowPlayingMotion()

    var body: some View {
        let track = trackFetcher.currentTrack
        let key = NowPlayingMotion.key(for: track)
        ZStack(alignment: .leading) {
            Group {
                if let track {
                    TrackDetail(track: track, trackFetcher: trackFetcher,
                                showDuration: false, playOnTap: false)
                        .offset(x: 8)
                } else {
                    Text("Nothing Playing").foregroundStyle(Color.gray)
                }
            }
            .id(key)
            .transition(TrackTextFade())
        }
        .animation(playback.hasShownSong ? motion.normal : nil, value: key)
        .onChange(of: key, initial: true) { _, song in playback.didShow(song) }
    }
}

private struct TrackTextFade: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .opacity(phase.isIdentity ? 1 : 0)
            .allowsHitTesting(phase.isIdentity)
    }
}

private struct PlayingProgressBar: View {
    let trackFetcher: TrackFetcher

    var body: some View {
        ProgressBar(state: trackFetcher.progress.bar ?? ProgressBar.State(),
                    song: NowPlayingMotion.key(for: trackFetcher.currentTrack),
                    queue: trackFetcher.queueSource) { amount in
            guard let seconds = Int(exactly: amount.rounded(.towardZero)) else { return "" }
            if amount < 60 {
                return "\(seconds) seconds left"
            } else {
                return Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond)) + " left"
            }
        }
    }
}
