import SwiftUI
import DJukeboxCommon

// A row of the queue. The same song can be queued twice, so the SHA1 alone
// doesn't identify a row.
struct QueueRow: Identifiable {
    let position: Int
    let track: AudioTrack

    struct ID: Hashable {
        let hash: String
        let occurrence: Int
    }

    let id: ID

    static func rows(for tracks: [AudioTrack]) -> [QueueRow] {
        var copies: [String: Int] = [:]
        return tracks.enumerated().map { position, track in
            let id = ID(hash: track.SHA1, occurrence: copies[track.SHA1, default: 0])
            copies[track.SHA1, default: 0] += 1
            return QueueRow(position: position, track: track, id: id)
        }
    }
}

// Remember the order actually shown in this window, even if several queue
// frames arrived between draws.
struct QueueMotion: Equatable {
    let source: UUID?
    let ids: [QueueRow.ID]

    func movedCount(since previous: Self?) -> Int? {
        guard let source, let previous, previous.source == source,
              ids != previous.ids else { return nil }

        // An append still fades in, even though zero existing rows moved.
        let positions = Dictionary(uniqueKeysWithValues: zip(previous.ids, previous.ids.indices))
        return ids.enumerated().count { index, id in
            guard let oldIndex = positions[id] else { return false }
            return index != oldIndex
        }
    }
}

public struct PlayingQueueView: View {
    @Environment(\.motion) private var motion
    @State private var previous: QueueMotion?
    var trackFetcher: TrackFetcher

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }
    
    public var body: some View {
        let rows = QueueRow.rows(for: trackFetcher.pendingTracks)
        let queue = QueueMotion(source: trackFetcher.queueSource, ids: rows.map(\.id))
        let animation = queue.movedCount(since: previous).flatMap { motion.move(count: $0) }
        VStack(spacing: 0) {
            DownloadStatusView(trackFetcher: trackFetcher)
            List {
                ForEach(rows) { row in
                    TrackDetail(track: row.track,
                                trackFetcher: self.trackFetcher,
                                playOnTap: false)
                        .transition(.opacity)
                }
                  .onDelete { delete(at: $0, shown: rows.map(\.track)) }
                  .onMove { move(source: $0, destination: $1, shown: rows.map(\.track)) }
            }
            .animation(animation, value: queue.ids)
            .onChange(of: queue, initial: true) { previous = queue }
            .djListChrome()
        }
        .downloadStatusMotion(trackFetcher)
    }

    // `shown` is the list the rows were drawn from
    func move(source: IndexSet, destination: Int, shown: [AudioTrack]? = nil) {
        trackFetcher.movePendingTrack(from: source, to: destination, shown: shown)
    }

    func delete(at offsets: IndexSet, shown: [AudioTrack]? = nil) {
        Log.d("delete @ \(offsets)")
        trackFetcher.removePendingTracks(at: offsets, shown: shown)
    }

}
