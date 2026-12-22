import SwiftUI
import DJukeboxCommon

#if os(macOS)

// XXX should split this out into two separate mac and iOS files

public struct TrackList: View {
    var client: Client
    @ObservedObject var trackFetcher: TrackFetcher

    public init(_ client: Client) {
        self.client = client
        self.trackFetcher = client.trackFetcher
    }

    public var body: some View {
        return VStack {
            Spacer()
            HStack() {
                Text(trackFetcher.trackTitle)
                if self.trackFetcher.tracks.count > 0 {
                    Button(action: {
                        Task {
                            await self.trackFetcher.playAll(self.trackFetcher.tracks)
                        }
                    }) {
                        Text("Play All")
                    }
                    // download every track shown here for offline playback
                    Button(action: {
                        self.trackFetcher.cache(tracks: self.trackFetcher.tracks)
                    }) {
                        Text("Cache All")
                    }
                }
            }
            List(trackFetcher.tracks) { track in
                Text(track.TrackNumber == nil ? track.Title : "\(track.TrackNumber!) - \(track.Title) - \(track.timeIntervalString)")
                  .foregroundStyle((self.trackFetcher.cachedTrackSHA1s.contains(track.SHA1) ? CacheStatus.full : .none).color)
                  .onTapGesture {
                      Task {
                          await self.trackFetcher.playTrack(withHash: track.SHA1)
                      }
                  }
                  .draggable(TrackDragItem(sha1: track.SHA1))
            }
            .djListChrome()
        }
    }
}

#else
// XXX MIDDLE

public struct TrackList: View {
    var client: Client
    @ObservedObject var trackFetcher: TrackFetcher

    public init(_ client: Client) {
        self.client = client
        self.trackFetcher = client.trackFetcher
    }

    public var body: some View {
        return VStack {
            Spacer()
            HStack() {
                Text(trackFetcher.trackTitle)
                if self.trackFetcher.tracks.count > 0 {

                    Menu {
                        Button {
                            Task {
                                await self.client.trackFetcher.playAll(self.trackFetcher.tracks.sorted())
                            }
                        } label: {
                            Label("Play All", systemImage: "play.fill")
                        }
                        Button {
                            self.client.trackFetcher.cache(tracks: self.trackFetcher.tracks)
                        } label: {
                            Label("Cache All", systemImage: "arrow.down.circle")
                        }
                    } label: {
                        Image(systemName: "plus").imageScale(.large)
                    }
                }
            }
            List(trackFetcher.tracks) { track in
                Text(track.TrackNumber == nil ? track.Title : "\(track.TrackNumber!) - \(track.Title) - \(track.timeIntervalString)")
                  .foregroundStyle((self.trackFetcher.cachedTrackSHA1s.contains(track.SHA1) ? CacheStatus.full : .none).color)
                  .onTapGesture {
                      Task {
                          await self.trackFetcher.playTrack(withHash: track.SHA1)
                      }
                  }
                  .draggable(TrackDragItem(sha1: track.SHA1))
            }
            .djListChrome()
        }
    }
}

#endif
