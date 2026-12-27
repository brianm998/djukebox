import SwiftUI

// Says that the track list is loading, or that it failed and will be retried.
// Takes no space otherwise.
public struct CatalogStatusView: View {
    var trackFetcher: TrackFetcher

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }

    enum Shown: Equatable {
        case gone, loading, failed

        init(_ state: CatalogLoadState) {
            switch state {
            case .loading: self = .loading
            case .failed: self = .failed
            case .idle, .loaded: self = .gone
            }
        }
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
              .transition(StatusFade())
        case .failed where trackFetcher.useLocalContentOnly:
            // nothing to retry: there is no local storage to read
            Text("Couldn't load tracks.")
              .foregroundStyle(DJTheme.textSecondary)
              .transition(StatusFade())
        case .failed:
            HStack {
                Text("Couldn't load tracks. Retrying…")
                  .foregroundStyle(DJTheme.textSecondary)
                Button("Retry Now") { trackFetcher.refreshTracks() }
            }
              .transition(StatusFade())
        case .idle, .loaded:
            EmptyView()
        }
    }
}

public extension View {
    // for the view holding the CatalogStatusView and the list below it
    func catalogStatusMotion(_ trackFetcher: TrackFetcher) -> some View {
        modifier(CatalogStatusMotion(trackFetcher: trackFetcher))
    }
}

private struct CatalogStatusMotion: ViewModifier {
    let trackFetcher: TrackFetcher

    func body(content: Content) -> some View {
        let shown = CatalogStatusView.Shown(trackFetcher.loadState)
        content.modifier(StatusAnimation(current: StatusMotion(shown: shown)))
    }
}
