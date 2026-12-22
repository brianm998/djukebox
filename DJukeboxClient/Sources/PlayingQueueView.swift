import SwiftUI
import DJukeboxCommon

// A row of the queue. The same song can be queued twice, so the SHA1 alone
// doesn't identify a row.
struct QueueRow: Identifiable {
    let position: Int
    let track: AudioTrack

    var id: String { "\(position)-\(track.SHA1)" }

    static func rows(for tracks: [AudioTrack]) -> [QueueRow] {
        tracks.enumerated().map { QueueRow(position: $0.offset, track: $0.element) }
    }
}

public struct PlayingQueueView: View {
    @ObservedObject var trackFetcher: TrackFetcher

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }
    
    public var body: some View {
        VStack(spacing: 0) {
            DownloadStatusView(trackFetcher: trackFetcher)
            List {
                ForEach(QueueRow.rows(for: trackFetcher.pendingTracks)) { row in
                    TrackDetail(track: row.track,
                                trackFetcher: self.trackFetcher,
                                playOnTap: false)
                }
                  .onDelete(perform: delete)
                  .onMove(perform: move)
            }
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
                do {
                    let queue = try await trackFetcher.audioPlayer.player?.movePlayingTrack(
                        withHash: trackToMove.SHA1,
                        fromIndex: startIndex,
                        toIndex: startIndex + positionsAhead)
                    if let queue {
                        self.trackFetcher.update(playingQueue: queue)
                    }
                } catch {
                    Log.w("could not move playing track: \(error)")
                }
            }
        } else if startIndex > endIndex {
            let positionsBehind = startIndex-endIndex
            Log.d("moving track \(trackToMove.SHA1) down \(positionsBehind) positions from \(startIndex)")
            Task {
                do {
                    let queue = try await trackFetcher.audioPlayer.player?.movePlayingTrack(
                        withHash: trackToMove.SHA1,
                        fromIndex: startIndex,
                        toIndex: startIndex - positionsBehind)
                    if let queue {
                        self.trackFetcher.update(playingQueue: queue)
                    }
                } catch {
                    Log.w("could not move playing track: \(error)")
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

