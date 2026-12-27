import Testing
@testable import DJukeboxClient

@MainActor
struct NowPlayingMotionTests {
    private func queue(_ track: AudioTrack, paused: Bool = false) -> PlayingQueue {
        PlayingQueue(isPaused: paused, tracks: [track],
                     playingTrackDuration: 60, playingTrackPosition: 10)
    }

    @Test func onlySongChangesAffectTheKey() {
        let fetcher = makeFetcher()
        func key() -> String? { NowPlayingMotion.key(for: fetcher.currentTrack) }
        #expect(key() == nil)
        fetcher.update(playingQueue: queue(makeTrack("a")))
        let first = key()
        #expect(first == "a")
        let session = fetcher.queueSession
        fetcher.updateProgress(position: 11, duration: 60)
        #expect(key() == first)
        fetcher.update(playingQueue: queue(makeTrack("a"), paused: true))
        #expect(key() == first)
        fetcher.update(playingQueue: queue(makeTrack("a", duration: "0:01:01"), paused: true))
        #expect(fetcher.currentTrack?.Duration == "0:01:01")
        #expect(key() == first)
        fetcher.update(playingQueue: queue(makeTrack("b")))
        #expect(key() != first)
        #expect(fetcher.queueSession == session)
    }

    @Test func firstSongIsImmediateThenEmptyAndPlayingCanFade() {
        var playback = NowPlayingMotion()
        playback.didShow(nil)
        #expect(!playback.hasShownSong)
        playback.didShow("a")
        #expect(playback.hasShownSong)
        playback.didShow(nil)
        #expect(playback.hasShownSong)
    }

    @Test func newTextSessionStartsWithFirstQueueAfterSwitchOrReconnect() {
        let fetcher = makeFetcher()
        fetcher.update(playingQueue: queue(makeTrack("a")))
        let local = fetcher.queueSession
        fetcher.queueType = .remote
        #expect(fetcher.queueSession == local)
        fetcher.update(playingQueue: queue(makeTrack("b")))
        let remote = fetcher.queueSession
        #expect(remote != local)

        let connected = StreamFrame(type: StreamFrame.connectedType, levels: nil,
                                    queue: nil, position: nil, history: nil)
        Client.route(connected, monitor: nil, fetcher: fetcher, history: nil, historyWriter: nil)
        #expect(fetcher.queueSession == remote)
        fetcher.update(playingQueue: queue(makeTrack("b")))
        let reconnected = fetcher.queueSession
        #expect(reconnected != remote)
        fetcher.update(playingQueue: queue(makeTrack("c")))
        #expect(fetcher.queueSession == reconnected)
    }
}
