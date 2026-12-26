import Foundation
import MediaPlayer
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

// The only tests that touch the process-wide command center; serialized so they
// don't see each other's registrations.
@MainActor
@Suite(.serialized)
struct RemoteCommandHandlerTests {

    private struct Rig {
        let fetcher: TrackFetcher
        let player: FakeAudioPlayer
        let commands: RemoteCommandHandler
    }

    // A fetcher whose local queue is playing one track.
    private func setUp() -> Rig {
        let track = makeTrack("a")
        let fetcher = makeFetcher(tracks: [track])
        let player = FakeAudioPlayer()
        player.playingTrack = track
        let local = AsyncAudioPlayer(player: player, fetcher: fetcher,
                                     history: HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher))
        fetcher.add(queueType: .local, withPlayer: local)
        fetcher.audioPlayer.player = local
        fetcher.currentTrack = track
        let commands = RemoteCommandHandler(trackFetcher: fetcher,
                                            interruptions: PlaybackInterruptions(trackFetcher: fetcher))
        return Rig(fetcher: fetcher, player: player, commands: commands)
    }

    @Test func playPauseAndToggleActOnTheLocalQueue() async {
        let rig = setUp()
        await rig.commands.perform(.pause)
        #expect(rig.player.isPaused)
        await rig.commands.perform(.pause)   // a second pause must not resume
        #expect(rig.player.isPaused)
        await rig.commands.perform(.play)
        #expect(!rig.player.isPaused)
        await rig.commands.perform(.togglePlayPause)
        #expect(rig.player.isPaused)
        await rig.commands.perform(.togglePlayPause)
        #expect(!rig.player.isPaused)
    }

    @Test func nextTrackStopsThePlayingTrack() async {
        let rig = setUp()
        await rig.commands.perform(.nextTrack)
        #expect(rig.player.stoppedIndexes == [-1])
    }

    @Test func commandsSucceedOnlyWhileThereIsSomethingToActOn() async throws {
        let rig = setUp()
        let center = MPRemoteCommandCenter.shared()
        defer { rig.commands.unregister(from: center) }
        rig.commands.register(on: center)

        rig.commands.refresh(center)
        #expect(center.playCommand.isEnabled)
        #expect(rig.commands.handle(.pause) == .success)
        for _ in 0..<100 where !rig.player.isPaused {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(rig.player.isPaused)

        rig.fetcher.currentTrack = nil
        rig.commands.refresh(center)
        #expect(!center.playCommand.isEnabled)
        #expect(!center.nextTrackCommand.isEnabled)
        #expect(rig.commands.handle(.play) == .commandFailed)

        // server mode: the phone makes no sound
        rig.fetcher.currentTrack = makeTrack("a")
        rig.fetcher.queueType = .remote
        rig.commands.refresh(center)
        #expect(rig.commands.handle(.play) == .commandFailed)

        // no player
        rig.fetcher.queueType = .local
        rig.fetcher.audioPlayer.player = nil
        rig.commands.refresh(center)
        #expect(rig.commands.handle(.play) == .commandFailed)
    }

    @Test func seekingIsOffAndRetiringUnregisters() {
        let rig = setUp()
        let center = MPRemoteCommandCenter.shared()
        defer { rig.commands.unregister(from: center) }
        rig.commands.register(on: center)
        rig.commands.refresh(center)

        #expect(!center.previousTrackCommand.isEnabled)
        #expect(!center.seekBackwardCommand.isEnabled)
        #expect(!center.seekForwardCommand.isEnabled)
        #expect(!center.skipBackwardCommand.isEnabled)
        #expect(!center.skipForwardCommand.isEnabled)
        #expect(!center.changePlaybackPositionCommand.isEnabled)

        rig.commands.retire()
        rig.commands.unregister(from: center)
        #expect(rig.commands.handle(.play) == .commandFailed)
        #expect(!center.playCommand.isEnabled)
        #expect(!center.pauseCommand.isEnabled)
        #expect(!center.togglePlayPauseCommand.isEnabled)
        #expect(!center.nextTrackCommand.isEnabled)
    }
}
