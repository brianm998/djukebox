import SwiftUI

// what the search panel says instead of showing a blank list
enum SearchMessage: Equatable {
    case tooShort
    case noMatches(String)

    @MainActor
    init?(query: String, hasResults: Bool) {
        let term = TrackFetcher.searchTerm(query)
        if term.count < TrackFetcher.minimumSearchLength {
            self = .tooShort
        } else if hasResults {
            return nil
        } else {
            self = .noMatches(term)
        }
    }
}

public struct SearchView: View {
    var trackFetcher: TrackFetcher
    @State private var searchQuery: String = "" 
    // kept here so that redrawing doesn't search again
    @State private var results: [AudioTrack] = []
    @State private var searchedQuery = ""

    private struct SearchKey: Equatable {
        let query: String
        let catalogRevision: Int
    }
    
    public init(_ client: Client) {
        self.trackFetcher = client.trackFetcher
    }

    public var body: some View {
        VStack {
            HStack {
                Spacer()
                TextField("all text search", text: $searchQuery)
                Spacer()
            }
            List {
                ForEach(results, id: \.self) { track in
                    TrackDetail(track: track,
                                trackFetcher: self.trackFetcher)
                }
            }
            .djListChrome()
            .overlay {
                // of the query the results are for, so typing doesn't flash "no matches"
                switch SearchMessage(query: searchedQuery, hasResults: !results.isEmpty) {
                case .tooShort:
                    ContentUnavailableView(
                        "Type at least \(TrackFetcher.minimumSearchLength) characters",
                        systemImage: "magnifyingglass")
                case .noMatches(let term):
                    ContentUnavailableView.search(text: term)
                case nil:
                    EmptyView()
                }
            }
        }
        .task(id: SearchKey(query: searchQuery, catalogRevision: trackFetcher.catalogRevision)) {
            // wait for a pause in typing; a newer key cancels this one
            if searchQuery != searchedQuery {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
            searchedQuery = searchQuery
            results = trackFetcher.search(for: searchQuery)
        }
    }
}
