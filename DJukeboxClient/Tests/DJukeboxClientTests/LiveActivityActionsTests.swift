import Foundation
import Testing
import DJukeboxLiveActivityShared
@testable import DJukeboxClient

@MainActor
private final class RecordingPlayer: AsyncAudioPlayerType {
    var isPaused = false
    var playingTrackPosition: TimeInterval { 0 }
    var calls: [String] = []
    var playUntilDates: [Date] = []
    var stoppedHashes: [(String, Int)] = []
    var queueAfterPlayUntil = PlayingQueue(isPaused: false, tracks: [],
                                           playingTrackDuration: nil, playingTrackPosition: nil)
    // what pausePlaying does to isPaused, like the real local player's toggle
    var pauseToggles = false

    func playTrack(withHash hash: String) async throws -> AudioTrack { throw AudioPlayerError.trackNotFound }
    func playTracks(_ tracks: [AudioTrack]) async throws -> Bool { true }
    func stopPlayingTrack(withHash hash: String, atIndex index: Int) async throws -> Bool {
        calls.append("stop")
        stoppedHashes.append((hash, index))
        return true
    }
    func movePlayingTrack(withHash hash: String, fromIndex: Int, toIndex: Int) async throws -> PlayingQueue {
        queueAfterPlayUntil
    }
    // what the queue read-back reports; nil means the canned queueAfterPlayUntil
    var listedTracks: [AudioTrack]?
    var listCount = 0
    func listPlayingQueue() async throws -> PlayingQueue {
        listCount += 1
        guard let listedTracks else { return queueAfterPlayUntil }
        return PlayingQueue(isPaused: isPaused, tracks: listedTracks,
                            playingTrackDuration: nil, playingTrackPosition: nil)
    }
    func update(with runtimeState: RuntimeState) {}
    func playRandomTrack() async throws -> AudioTrack { throw AudioPlayerError.noTrackAvailable }
    func playRandomTrack(forArtist artist: String) async throws -> AudioTrack { throw AudioPlayerError.noTrackAvailable }
    func playNewRandomTrack() async throws -> AudioTrack { throw AudioPlayerError.noTrackAvailable }
    func playNewRandomTrack(forArtist artist: String) async throws -> AudioTrack { throw AudioPlayerError.noTrackAvailable }
    func clearPlayingQueue() async throws -> Bool { calls.append("clear"); return true }
    func pausePlaying() async throws -> Bool {
        calls.append("pause")
        if pauseToggles { isPaused.toggle() } else { isPaused = true }
        return true
    }
    func resumePlaying() async throws -> Bool { calls.append("resume"); isPaused = false; return true }
    func shuffleQueue() {}
    func setPlayForever(_ enabled: Bool) async throws {}
    func playUntil(date: Date) async throws -> PlayingQueue {
        calls.append("playUntil")
        playUntilDates.append(date)
        return queueAfterPlayUntil
    }
}

@MainActor
private final class FakeBrowser: LiveActivityBrowsing {
    var playbackMode: PlaybackMode
    var serverAnswers: Bool
    var calls: [String] = []

    init(mode: PlaybackMode, serverAnswers: Bool = true) {
        self.playbackMode = mode
        self.serverAnswers = serverAnswers
    }

    func switchToLocal() { calls.append("local"); playbackMode = .local }
    func switchToServer() async -> PlaybackMode {
        calls.append("server")
        if serverAnswers { playbackMode = .server }
        return playbackMode
    }
}

@MainActor
struct LiveActivityActionsTests {
    private struct Rig {
        let actions: LiveActivityActions
        let player: RecordingPlayer
        let fetcher: TrackFetcher
        let browser: FakeBrowser
        let acted: Counter
    }

    @MainActor final class Counter { var n = 0 }

    private func makeRig(current: AudioTrack? = nil, paused: Bool = false,
                         mode: PlaybackMode = .local, serverAnswers: Bool = true,
                         connected: Bool = true, now: Date = Date()) -> Rig {
        let fetcher = makeFetcher(tracks: [makeTrack("a")])
        let player = RecordingPlayer()
        player.isPaused = paused
        if let current { player.listedTracks = [current] }
        fetcher.queues[.local] = player
        fetcher.queueType = .local
        fetcher.currentTrack = current
        let browser = FakeBrowser(mode: mode, serverAnswers: serverAnswers)
        let acted = Counter()
        let actions = LiveActivityActions(
            browser: browser,
            fetcherProvider: { connected ? fetcher : nil },
            didAct: { acted.n += 1 },
            now: { now })
        return Rig(actions: actions, player: player, fetcher: fetcher, browser: browser, acted: acted)
    }

    @Test func refreshReadsTheQueueOnceAndPublishesOnce() async {
        let rig = makeRig(current: makeTrack("a"))
        await rig.actions.refresh()
        #expect(rig.player.listCount == 1)
        #expect(rig.acted.n == 1)
    }

    @Test func refreshWithoutAClientDoesNothing() async {
        let rig = makeRig(current: makeTrack("a"), connected: false)
        await rig.actions.refresh()
        #expect(rig.player.listCount == 0)
        #expect(rig.acted.n == 0)
    }

    @Test func playWithEmptyQueuePlaysAnHourThenResumes() async {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let rig = makeRig(paused: true, now: now)
        await rig.actions.playPause()
        #expect(rig.player.playUntilDates == [now.addingTimeInterval(3600)])
        #expect(rig.player.calls == ["playUntil", "resume"])
        #expect(rig.acted.n == 1)
    }

    @Test func playWithEmptyQueueWhenAlreadyPlayingDoesNotResume() async {
        let rig = makeRig(paused: false)
        await rig.actions.playPause()
        #expect(rig.player.calls == ["playUntil"])
    }

    @Test func playingTrackIsPausedOnce() async {
        let rig = makeRig(current: makeTrack("a"), paused: false)
        await rig.actions.playPause()
        #expect(rig.player.calls == ["pause"])
        #expect(rig.player.isPaused)
    }

    @Test func pausedTrackIsResumed() async {
        let rig = makeRig(current: makeTrack("a"), paused: true)
        await rig.actions.playPause()
        #expect(rig.player.calls == ["resume"])
        #expect(!rig.player.isPaused)
    }

    @Test func doubleTapPausesThenResumesNeverDoublePauses() async {
        let rig = makeRig(current: makeTrack("a"), paused: false)
        rig.player.pauseToggles = true
        await rig.actions.playPause()
        await rig.actions.playPause()
        #expect(rig.player.calls == ["pause", "resume"])
    }

    @Test func stopClearsQueueAndSkipsCurrentTrack() async {
        let rig = makeRig(current: makeTrack("a"))
        await rig.actions.stop()
        #expect(rig.player.calls == ["clear", "stop"])
        #expect(rig.player.stoppedHashes.first?.0 == "a")
        #expect(rig.player.stoppedHashes.first?.1 == -1)
        #expect(rig.acted.n == 1)
    }

    @Test func stopWithNothingPlayingIsHarmless() async {
        let rig = makeRig()
        await rig.actions.stop()
        #expect(rig.player.calls == ["clear"])
    }

    @Test func emptyFetcherButServerPlayingPausesInsteadOfPlayUntil() async {
        let rig = makeRig()
        rig.player.listedTracks = [makeTrack("x")]
        await rig.actions.playPause()
        #expect(rig.player.calls == ["pause"])
    }

    @Test func emptyFetcherStopSkipsTheServersPlayingTrack() async {
        let rig = makeRig()
        rig.player.listedTracks = [makeTrack("x")]
        await rig.actions.stop()
        #expect(rig.player.calls == ["clear", "stop"])
        #expect(rig.player.stoppedHashes.first?.0 == "x")
        #expect(rig.player.stoppedHashes.first?.1 == -1)
    }

    @Test func staleCachedPlayingButServerPausedResumes() async {
        let rig = makeRig(current: makeTrack("a"), paused: true)
        rig.fetcher.queues[.remote] = rig.player
        rig.fetcher.queueType = .remote
        rig.fetcher.update(playingQueue: PlayingQueue(
            isPaused: false, tracks: [makeTrack("a")],
            playingTrackDuration: nil, playingTrackPosition: nil))
        await rig.actions.playPause()
        #expect(rig.player.calls == ["resume"])
    }

    @Test func toggleToLocalSwitchesBrowser() async {
        let rig = makeRig(mode: .server)
        await rig.actions.setMode(local: true)
        #expect(rig.browser.calls == ["local"])
        #expect(rig.browser.playbackMode == .local)
    }

    @Test func toggleToServerSwitchesBrowser() async {
        let rig = makeRig(mode: .local)
        await rig.actions.setMode(local: false)
        #expect(rig.browser.calls == ["server"])
        #expect(rig.browser.playbackMode == .server)
    }

    // the lock screen says local while this device's queue is shown online
    @Test func toggleToServerFromTheOwnQueueShownOnlineShowsTheServers() async {
        let rig = makeRig(mode: .server)
        rig.fetcher.queues[.remote] = RecordingPlayer()
        await rig.actions.setMode(local: false)
        #expect(rig.player.calls == ["pause"])
        #expect(rig.fetcher.queueType == .remote)
    }

    @Test func toggleToServerWithNoServerStaysLocal() async {
        let rig = makeRig(mode: .local, serverAnswers: false)
        await rig.actions.setMode(local: false)
        #expect(rig.browser.calls == ["server"])
        #expect(rig.browser.playbackMode == .local)
        #expect(rig.fetcher.userError?.message.contains("Couldn't reach the server") == true)
    }

    @Test func noConnectedClientDoesNothing() async {
        let rig = makeRig(current: makeTrack("a"), connected: false)
        await rig.actions.playPause()
        await rig.actions.stop()
        await rig.actions.setMode(local: true)
        #expect(rig.player.calls.isEmpty)
        #expect(rig.browser.calls.isEmpty)
        #expect(rig.acted.n == 0)
    }

    @Test func registryHandlerIsNilUntilSet() {
        // the extension process never sets it, so the intents no-op there
        let saved = LiveActivityActionRegistry.handler
        LiveActivityActionRegistry.handler = nil
        #expect(LiveActivityActionRegistry.handler == nil)
        LiveActivityActionRegistry.handler = saved
    }
}
