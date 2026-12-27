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
                  .onDelete(perform: delete)
                  .onMove(perform: move)
            }
            .animation(animation, value: queue.ids)
            .onChange(of: queue, initial: true) { previous = queue }
            .djListChrome()
        }
    }

    func move(source: IndexSet, destination: Int) {
        let endIndex = destination
        let count = trackFetcher.pendingTracks.count
        // the queue can shrink while a row is being dragged
        guard let startIndex = source.min(),
              startIndex < count,
              endIndex <= count
        else {
            Log.w("ignoring stale move of \(Array(source)) to \(destination) with \(count) pending tracks")
            return
        }
        let trackToMove = trackFetcher.pendingTracks[startIndex]
        if startIndex < endIndex {
            let positionsAhead = endIndex-startIndex-1
            Log.d("moving track \(trackToMove.SHA1) up \(positionsAhead) positions from \(startIndex)")
            Task {
                await trackFetcher.perform("Couldn't move the track") {
                    let queue = try await $0.movePlayingTrack(withHash: trackToMove.SHA1,
                                                              fromIndex: startIndex,
                                                              toIndex: startIndex + positionsAhead)
                    self.trackFetcher.update(playingQueue: queue)
                }
            }
        } else if startIndex > endIndex {
            let positionsBehind = startIndex-endIndex
            Log.d("moving track \(trackToMove.SHA1) down \(positionsBehind) positions from \(startIndex)")
            Task {
                await trackFetcher.perform("Couldn't move the track") {
                    let queue = try await $0.movePlayingTrack(withHash: trackToMove.SHA1,
                                                              fromIndex: startIndex,
                                                              toIndex: startIndex - positionsBehind)
                    self.trackFetcher.update(playingQueue: queue)
                }
            }
        } else {
            Log.d("not moving at all")
        }
    }

    func delete (at offsets: IndexSet) {
        Log.d("delete @ \(offsets)")

        // highest first, so a removal doesn't shift the ones still to be removed
        offsets.reversed().forEach { index in
            Log.d("index \(index)")
            trackFetcher.removeItemFromPlayingQueue(at: index)
        }
    }

}

