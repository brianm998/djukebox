import SwiftUI
import DJukeboxClient
import DJukeboxCommon

public struct NaviAlbumList: View {
    // Observe the fetcher and derive the album list from the live catalog, keyed
    // by artist name, rather than freezing a snapshot at navigation time — otherwise
    // a catalog change (e.g. switching to local/offline) can't refresh this view.
    @ObservedObject var trackFetcher: TrackFetcher
    let artist: String
    let title: String

    public init(_ client: Client, artist: String, title: String) {
        self.trackFetcher = client.trackFetcher
        self.artist = artist
        self.title = title
    }

    public var body: some View {
        let albums = trackFetcher.albums(forArtist: artist)
        return List(albums, id: \.Album) { album in
            NavigationLink(value: BrowseRoute.tracks(album: album)) {
                Text(album.Album ?? "Singles")
                  .foregroundStyle((self.trackFetcher.albumCacheStatus[TrackFetcher.albumStatusKey(artist: album.Artist, album: album.Album)] ?? .none).color)
            }
        }
          .djListChrome()
          .navigationTitle(Text(title))
          .navigationBarTitleDisplayMode(.inline)
          .toolbar {
              ToolbarItem(placement: .navigationBarTrailing) {
                  Menu {
                      Button {
                          Task {
                              await self.trackFetcher.perform("Couldn't play a new random track") {
                                  _ = try await $0.playNewRandomTrack(forArtist: self.artist)
                              }
                          }
                      } label: {
                          Label("Play New Random Track", systemImage: "shuffle")
                      }
                      Button {
                          Task {
                              await self.trackFetcher.perform("Couldn't play a random track") {
                                  _ = try await $0.playRandomTrack(forArtist: self.artist)
                              }
                          }
                      } label: {
                          Label("Play Random Track", systemImage: "shuffle")
                      }
                      Button {
                          self.trackFetcher.cacheTracks(forArtist: self.artist)
                      } label: {
                          Label("Cache All", systemImage: "arrow.down.circle")
                      }
                  } label: {
                      Image(systemName: "plus").imageScale(.large)
                  }
              }
          }
    }
}
