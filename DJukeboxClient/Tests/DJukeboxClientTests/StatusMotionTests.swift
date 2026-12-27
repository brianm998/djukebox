import SwiftUI
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

@MainActor
struct StatusMotionTests {
    private let motion = Motion(enabled: true, reduced: false)

    @Test func onlyAChangeFromTheSameQueueAnimates() {
        let hidden = StatusMotion(shown: false)
        let shown = StatusMotion(shown: true)
        // already there when the view first appears
        #expect(shown.animation(since: nil, motion) == nil)
        #expect(shown.animation(since: hidden, motion) == motion.normal)
        #expect(hidden.animation(since: shown, motion) == motion.normal)
        #expect(shown.animation(since: shown, motion) == nil)
        #expect(shown.animation(since: hidden, .off) == nil)
        #expect(shown.animation(since: hidden, Motion(enabled: true, reduced: true)) == nil)
        let other = StatusMotion(shown: true, source: UUID())
        #expect(other.animation(since: hidden, motion) == nil)
    }

    @Test func aNewErrorChangesTheBannerKeyEvenWithTheSameText() async {
        let fetcher = makeFetcher()
        #expect(ErrorBanner.key(fetcher) == nil)
        await fetcher.perform("Couldn't play") { _ in throw AudioPlayerError.trackNotFound }
        let message = fetcher.userError?.message
        let first = ErrorBanner.key(fetcher)
        #expect(first != nil)
        #expect(ErrorBanner.key(fetcher) == first)
        await fetcher.perform("Couldn't play") { _ in throw AudioPlayerError.trackNotFound }
        #expect(fetcher.userError?.message == message)
        #expect(ErrorBanner.key(fetcher) != first)
    }

    @Test func downloadCountsDoNotAnimateButSectionsAndFailuresDo() {
        func shown(songs: Int? = nil, finished: Int, total: Int,
                   failed: [String] = [], reason: String = "HTTP 404") -> DownloadStatusView.Shown {
            DownloadStatusView.Shown(
                songs: songs.map { QueueTransfer.SongCount(here: $0, total: 3) },
                progress: TrackDownloads.Progress(finished: finished, total: total),
                failures: failed.map { TrackDownloads.Failure(track: makeTrack($0), reason: reason) })
        }
        #expect(shown(songs: 1, finished: 1, total: 3) == shown(songs: 2, finished: 2, total: 3))
        #expect(shown(finished: 0, total: 0) != shown(finished: 0, total: 3))
        #expect(shown(finished: 2, total: 3) != shown(finished: 3, total: 3))
        #expect(shown(finished: 1, total: 1) != shown(songs: 1, finished: 1, total: 1))
        #expect(shown(finished: 1, total: 1) != shown(finished: 1, total: 1, failed: ["a"]))
        #expect(shown(finished: 2, total: 2, failed: ["a"])
                    != shown(finished: 2, total: 2, failed: ["a", "b"]))
        #expect(shown(finished: 1, total: 1, failed: ["a"])
                    == shown(finished: 1, total: 1, failed: ["a"], reason: "timed out"))
    }

    @Test func catalogStatusIsLoadingFailedOrGone() {
        typealias Shown = CatalogStatusView.Shown
        #expect(Shown(.idle) == .gone)
        #expect(Shown(.loaded) == .gone)
        #expect(Shown(.loading) == .loading)
        #expect(Shown(.failed) == .failed)
    }

    @Test func aDifferentSearchFailureReasonDoesNotAnimate() {
        #expect(searchFailureKey("a") == searchFailureKey("b"))
        #expect(searchFailureKey(nil) != searchFailureKey("a"))
    }

    @Test func theProblemLineAnimatesOnlyWithinOneQueue() {
        let fetcher = makeFetcher()
        let queue = PlayingQueue(isPaused: true, tracks: [makeTrack("a")],
                                 playingTrackDuration: 60, playingTrackPosition: 1)
        func key() -> StatusMotion<Bool> { PlaybackProblemMotion.key(fetcher) }

        let empty = key()
        fetcher.update(playingQueue: queue)
        fetcher.playbackProblem = .serverUnreachable
        // came with the first queue
        #expect(key().animation(since: empty, motion) == nil)

        let problem = key()
        fetcher.playbackProblem = .repeatedFailures
        #expect(key() == problem)
        fetcher.playbackProblem = nil
        #expect(key().animation(since: problem, motion) == motion.normal)

        let local = key()
        fetcher.queueType = .remote
        fetcher.playbackProblem = .serverUnreachable
        #expect(key().animation(since: local, motion) == nil)
    }
}
