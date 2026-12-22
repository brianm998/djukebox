import SwiftUI
import DJukeboxCommon

public struct AlbumList: View {
    @ObservedObject var trackFetcher: TrackFetcher

    public init(_ client: Client) {
        self.trackFetcher = client.trackFetcher
    }

    public var body: some View {
        VStack {
            Spacer()
            HStack {
                Text(trackFetcher.albumTitle)
                if self.trackFetcher.albums.count > 0 {
                    Button(action: {
                        // the list can empty between drawing and tapping
                        guard let artist = self.trackFetcher.albums.first?.Artist else {
                            Log.w("no artist to play")
                            return
                        }
                        Task {
                            do {
                                _ = try await self.trackFetcher.audioPlayer.player?.playRandomTrack(forArtist: artist)
                            } catch {
                                Log.w("could not play random track: \(error)")
                            }
                            self.trackFetcher.refreshQueue()
                        }
                    }) {
                        Text("Random")
                    }
                    Button(action: {
                        // the list can empty between drawing and tapping
                        guard let artist = self.trackFetcher.albums.first?.Artist else {
                            Log.w("no artist to play")
                            return
                        }
                        Task {
                            do {
                                _ = try await self.trackFetcher.audioPlayer.player?.playNewRandomTrack(forArtist: artist)
                            } catch {
                                Log.w("could not play new random track: \(error)")
                            }
                            self.trackFetcher.refreshQueue()
                        }
                    }) {
                        Text("New Random")
                    }
                }
            }
            List(trackFetcher.albums, id: \.Album) { artist in
                Text(artist.Album ?? "Singles") // XXX constant
                  .foregroundStyle((self.trackFetcher.albumCacheStatus[TrackFetcher.albumStatusKey(artist: artist.Artist, album: artist.Album)] ?? .none).color)
                  .frame(maxWidth: .infinity, alignment: .leading)
                  .contentShape(Rectangle())
                  .onTapGesture {
                      self.trackFetcher.showTracks(for: artist)
                  }
                  .albumTearOut(artist: artist.Artist, album: artist.Album)
            }
            .djListChrome()
        }
    }
}

