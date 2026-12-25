import SwiftUI
import DJukeboxCommon

extension EnvironmentValues {
    // The fetcher behind a window's browse panels, set by LayoutView on macOS.
    // Unset on iPad and iPhone, where one fetcher does both jobs.
    @Entry var browseFetcher: TrackFetcher?
}

public struct TrackDetail: View {
    @Environment(\.browseFetcher) private var browseFetcher

    var track: AudioTrack
    var trackFetcher: TrackFetcher

    var showDuration = true
    var playOnTap = true

    public init(track: AudioTrack,
                trackFetcher: TrackFetcher,
                showDuration: Bool = true,
                playOnTap: Bool = true)
    {
        self.track = track
        self.trackFetcher = trackFetcher
        self.showDuration = showDuration
        self.playOnTap = playOnTap
    }
    
    // What the artist and album links drive. Playback stays on `trackFetcher`.
    static func linkFetcher(browse: TrackFetcher?, playback: TrackFetcher) -> TrackFetcher {
        browse ?? playback
    }

    private var links: TrackFetcher {
        Self.linkFetcher(browse: browseFetcher, playback: trackFetcher)
    }

    public var body: some View {
        HStack(alignment: .center) {
            if layoutIsLarge() {
                Button(action: {
                           self.links.showAlbums(forArtist: self.track.Artist)
                       }) {
                    Text(track.Credit).underline().foregroundStyle(DJTheme.neonCyan)
                }.buttonStyle(.plain)
                if self.hasAlbum(track) {
                    Button(action: {
                               self.links.showTracks(for: self.track)
                           }) {
                        Text(track.Album!).underline().foregroundStyle(DJTheme.neonCyan)
                    }.buttonStyle(.plain)
                }
                Text(track.Title)
                if showDuration && track.Duration != nil {
                    Text(track.Duration!)
                }
            } else {
                VStack(alignment: .leading) {
                    // Plain text, not buttons: showAlbums/showTracks only drive
                    // the large layout's columns, not the iPhone browse stack.
                    Text(track.Credit).foregroundStyle(DJTheme.neonCyan)
                    if self.hasAlbum(track) {
                        Text(track.Album!).foregroundStyle(DJTheme.neonCyan)
                    }
                    Text(track.Title)
                    if false && showDuration && track.Duration != nil {
                        Text(track.Duration!)
                    }
                }
            }
        }
          .onTapGesture {
              if self.playOnTap {
                  Task {
                      await self.trackFetcher.playTrack(withHash: self.track.SHA1)
                  }
              }
          }
    }
    
    private func hasAlbum(_ track: AudioTrack) -> Bool {
        return track.Album != nil
    }
}

