import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

// Records the pause and resume commands it is sent.
@MainActor
private final class CommandPlayer: AsyncAudioPlayerType {
    var isPaused = false
    var playingTrackPosition: TimeInterval { 0 }
    var commands: [String] = []

    func pausePlaying() async throws -> Bool { commands.append("pause"); return true }
    func resumePlaying() async throws -> Bool { commands.append("resume"); return true }
    func listPlayingQueue() async throws -> PlayingQueue {
        PlayingQueue(isPaused: isPaused, tracks: [],
                     playingTrackDuration: nil, playingTrackPosition: nil)
    }
    func playTrack(withHash hash: String) async throws -> AudioTrack { throw AudioPlayerError.trackNotFound }
    func playTracks(_ tracks: [AudioTrack]) async throws -> Bool { false }
    func stopPlayingTrack(withHash hash: String, atIndex index: Int) async throws -> Bool { false }
    func movePlayingTrack(withHash hash: String, fromIndex: Int, toIndex: Int) async throws -> PlayingQueue {
        throw AudioPlayerError.moveFailed
    }
    func update(with runtimeState: RuntimeState) {}
    func playRandomTrack() async throws -> AudioTrack { throw AudioPlayerError.noTrackAvailable }
    func playRandomTrack(forArtist artist: String) async throws -> AudioTrack { throw AudioPlayerError.noTrackAvailable }
    func playNewRandomTrack() async throws -> AudioTrack { throw AudioPlayerError.noTrackAvailable }
    func playNewRandomTrack(forArtist artist: String) async throws -> AudioTrack { throw AudioPlayerError.noTrackAvailable }
    func clearPlayingQueue() async throws -> Bool { false }
    func shuffleQueue() async throws {}
    func playUntil(date: Date) async throws -> PlayingQueue { throw AudioPlayerError.noTrackAvailable }
    func setPlayForever(_ enabled: Bool) async throws {}
}

@MainActor
struct PlaybackControlMotionTests {
    @Test func eachStateHasItsLabelAndSymbol() {
        let play = PlayPauseState(showsPlayButton: true)
        let pause = PlayPauseState(showsPlayButton: false)
        #expect(play == .play && pause == .pause)
        #expect(play.label == "Play")
        #expect(pause.label == "Pause")
        #expect(play.symbol == "play.fill")
        #expect(pause.symbol == "pause.fill")
    }

    @Test(arguments: [(PlayPauseState.play, "resume"), (.pause, "pause")])
    func aTapSendsTheCommandShownOnce(state: PlayPauseState, command: String) async throws {
        let fetcher = makeFetcher()
        let player = CommandPlayer()
        // the player's own state differs from what is on screen
        player.isPaused = state == .pause
        fetcher.add(queueType: .local, withPlayer: player)
        try fetcher.watch(queue: .local)

        await state.send(with: fetcher)

        #expect(player.commands == [command])
    }

    private func shown(_ fetcher: TrackFetcher) -> TimeRemainingMotion {
        TimeRemainingMotion(source: fetcher.queueSource, playForever: fetcher.playForever,
                            totalDuration: fetcher.progress.totalDuration)
    }

    private func queue(_ hashes: [String], position: Double = 10,
                       playForever: Bool = false) -> PlayingQueue {
        PlayingQueue(isPaused: false, tracks: hashes.map { makeTrack($0) },
                     playingTrackDuration: hashes.isEmpty ? nil : 60,
                     playingTrackPosition: hashes.isEmpty ? nil : position,
                     playForever: playForever)
    }

    @Test func timeRemainingFadesOnlyWhenItsFormChanges() {
        let fetcher = makeFetcher()
        let unread = shown(fetcher)
        fetcher.update(playingQueue: queue(["a"]))
        let first = shown(fetcher)
        #expect(first.form == .times)
        #expect(!first.fades(since: nil))
        #expect(!first.fades(since: unread))

        fetcher.update(playingQueue: queue(["a"], position: 11))
        #expect(!shown(fetcher).fades(since: first))

        fetcher.update(playingQueue: queue(["a"], playForever: true))
        let forever = shown(fetcher)
        #expect(forever.form == .forever)
        #expect(forever.fades(since: first))

        fetcher.update(playingQueue: queue([]))
        let hidden = shown(fetcher)
        #expect(hidden.form == .hidden)
        #expect(hidden.fades(since: forever))
    }

    @Test func timeRemainingIsImmediateAfterASwitchOrReconnect() {
        let fetcher = makeFetcher()
        fetcher.update(playingQueue: queue(["a"]))
        let local = shown(fetcher)

        fetcher.queueType = .remote
        #expect(!shown(fetcher).fades(since: local))
        fetcher.update(playingQueue: queue([]))
        let remote = shown(fetcher)
        #expect(remote.form != local.form)
        #expect(!remote.fades(since: local))

        fetcher.streamConnected()
        fetcher.update(playingQueue: queue(["a"]))
        #expect(!shown(fetcher).fades(since: remote))
    }
}
