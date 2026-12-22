import SwiftUI

public struct SearchView: View {
    @ObservedObject var trackFetcher: TrackFetcher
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
