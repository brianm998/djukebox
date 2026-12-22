import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

@MainActor
struct PlaybackInterruptionsTests {

    // A fetcher whose local queue is playing one track.
    private func setUp() -> (TrackFetcher, FakeAudioPlayer, PlaybackInterruptions) {
        let track = makeTrack("a")
        let fetcher = makeFetcher(tracks: [track])
        let player = FakeAudioPlayer()
        player.playingTrack = track
        fetcher.add(queueType: .local,
                    withPlayer: AsyncAudioPlayer(player: player, fetcher: fetcher,
                                                 history: HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)))
        return (fetcher, player, PlaybackInterruptions(trackFetcher: fetcher))
    }

    @Test func resumesAfterInterruption() async {
        let (fetcher, player, interruptions) = setUp()
        await interruptions.began()
        #expect(player.isPaused)
        await interruptions.ended(shouldResume: true)
        #expect(!player.isPaused)
        withExtendedLifetime(fetcher) {}
    }

    @Test func staysPausedWithoutShouldResume() async {
        let (fetcher, player, interruptions) = setUp()
        await interruptions.began()
        await interruptions.ended(shouldResume: false)
        #expect(player.isPaused)
        withExtendedLifetime(fetcher) {}
    }

    @Test func doesNotResumeWhatWasAlreadyPaused() async {
        let (fetcher, player, interruptions) = setUp()
        player.isPaused = true
        await interruptions.began()
        await interruptions.ended(shouldResume: true)
        #expect(player.isPaused)
        withExtendedLifetime(fetcher) {}
    }

    @Test func pausesWhenHeadphonesAreUnplugged() async {
        let (fetcher, player, interruptions) = setUp()
        await interruptions.outputDeviceRemoved()
        #expect(player.isPaused)
        withExtendedLifetime(fetcher) {}
    }

    @Test func unpluggingDuringInterruptionCancelsResume() async {
        let (fetcher, player, interruptions) = setUp()
        await interruptions.began()
        await interruptions.outputDeviceRemoved()
        await interruptions.ended(shouldResume: true)
        #expect(player.isPaused)
        withExtendedLifetime(fetcher) {}
    }

    @Test func userPauseAfterResumingElsewhereSticks() async {
        let (fetcher, player, interruptions) = setUp()
        await interruptions.began()
        player.isPaused = false   // resumed from inside the app
        interruptions.playbackDidChange()
        player.isPaused = true    // then paused by the user
        await interruptions.ended(shouldResume: true)
        #expect(player.isPaused)
        withExtendedLifetime(fetcher) {}
    }
}
