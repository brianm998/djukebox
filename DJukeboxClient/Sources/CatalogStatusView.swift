import SwiftUI

// Says that the track list is loading, or that it failed and will be retried.
// Takes no space otherwise.
public struct CatalogStatusView: View {
    @ObservedObject var trackFetcher: TrackFetcher

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }

    public var body: some View {
        switch trackFetcher.loadState {
        case .loading:
            HStack {
                ProgressView()
                  .controlSize(.small)
                Text("Loading tracks…")
                  .foregroundStyle(DJTheme.textSecondary)
            }
        case .failed:
            HStack {
                Text("Couldn't load tracks. Retrying…")
                  .foregroundStyle(DJTheme.textSecondary)
                Button("Retry Now") { trackFetcher.refreshTracks() }
            }
        case .idle, .loaded:
            EmptyView()
        }
    }
}
