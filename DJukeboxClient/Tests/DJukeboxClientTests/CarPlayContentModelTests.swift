import Foundation
import Testing
@testable import DJukeboxClient

@MainActor
private final class RecordingFetcher: TrackFetcher {
    var calls: [String] = []
    var deadlines: [Date] = []
    override func playRandomTrack(fromDownloads: Bool) -> Task<Bool, Never> { calls.append("random"); return Task { true } }
    override func playNewRandomTrack(fromDownloads: Bool) -> Task<Bool, Never> { calls.append("new"); return Task { true } }
    override func shuffleQueue() -> Task<Bool, Never> { calls.append("shuffle"); return Task { true } }
    override func playUntil(date: Date, fromDownloads: Bool) -> Task<Bool, Never> { deadlines.append(date); return Task { true } }
    override func clearPlayingQueue() -> Task<Bool, Never> { calls.append("clear"); return Task { true } }
}

@MainActor
private final class FakePlayer: AsyncAudioPlayerType {
    var isPaused = false
    var playingTrackPosition: TimeInterval { 0 }
    var calls: [String] = []
    var queued: [AudioTrack] = []
    // what a random pick or a fill adds; nil if the pick fails
    var pick: AudioTrack?
    var fillFails = false

    private func start(_ tracks: [AudioTrack]) {
        queued += tracks
        if !tracks.isEmpty { isPaused = false }
    }
    private func picked() throws -> AudioTrack {
        guard let pick else { throw AudioPlayerError.noTrackAvailable }
        start([pick])
        return pick
    }
    private var snapshot: PlayingQueue {
        PlayingQueue(isPaused: isPaused, tracks: queued, playingTrackDuration: nil, playingTrackPosition: nil)
    }

    func playTrack(withHash hash: String) async throws -> AudioTrack {
        calls.append("track:\(hash)"); start([makeTrack(hash)]); return makeTrack(hash)
    }
    func playTracks(_ tracks: [AudioTrack]) async throws -> Bool {
        calls.append("tracks:" + tracks.map(\.SHA1).joined(separator: ",")); start(tracks); return true
    }
    func clearPlayingQueue() async throws -> Bool { calls.append("clear"); queued = []; return true }
    func stopPlayingTrack(withHash hash: String, atIndex index: Int) async throws -> Bool { true }
    func movePlayingTrack(withHash hash: String, fromIndex: Int, toIndex: Int) async throws -> PlayingQueue {
        PlayingQueue(isPaused: false, tracks: [], playingTrackDuration: nil, playingTrackPosition: nil)
    }
    func listPlayingQueue() async throws -> PlayingQueue { snapshot }
    func update(with runtimeState: RuntimeState) {}
    func playRandomTrack() async throws -> AudioTrack { try picked() }
    func playRandomTrack(forArtist artist: String) async throws -> AudioTrack { try picked() }
    func playNewRandomTrack() async throws -> AudioTrack { try picked() }
    func playNewRandomTrack(forArtist artist: String) async throws -> AudioTrack { try picked() }
    // a toggle, as the on-device player's is
    func pausePlaying() async throws -> Bool { calls.append("pause"); isPaused.toggle(); return true }
    func resumePlaying() async throws -> Bool { calls.append("resume"); isPaused = false; return true }
    func shuffleQueue() {}
    func setPlayForever(_ enabled: Bool) async throws {}
    func playUntil(date: Date) async throws -> PlayingQueue {
        if fillFails { throw AudioPlayerError.noTrackAvailable }
        if let pick { start([pick]) }
        return snapshot
    }
}

private func track(_ sha: String, artist: String, album: String?, number: String? = nil) -> AudioTrack {
    AudioTrack(Credit: artist, Artist: artist, Album: album, Conductor: nil,
               Title: "T\(sha)", Filename: "\(sha).mp3", SHA1: sha, Duration: "0:01:00",
               AudioBitrate: nil, SampleRate: nil, TrackNumber: number,
               Genre: nil, Year: nil, OriginalDate: nil)
}

@MainActor
private func rig(cached: Set<String>, maxItems: Int = 100)
    -> (CarPlayContentModel, TrackFetcher, FakePlayer)
{
    let tracks = [
        track("a1", artist: "Abba", album: "Arrival", number: "1"),
        track("a2", artist: "Abba", album: "Arrival", number: "2"),
        track("a3", artist: "Abba", album: "Gold"),
        track("b1", artist: "Beck", album: "Odelay"),
        track("c1", artist: "Cher", album: "Believe"),
        track("n1", artist: "99 Ballons", album: nil),
    ]
    let fetcher = makeFetcher(tracks: tracks)
    var artistMap: [String: AudioTrack] = [:]
    for t in tracks { artistMap[t.Artist] = t }
    fetcher.artists = Array(artistMap.values).sorted()
    fetcher.cachedTrackSHA1s = cached
    let player = FakePlayer()
    fetcher.queues[.local] = player
    fetcher.queueType = .local
    fetcher.audioPlayer.player = player
    return (CarPlayContentModel(trackFetcher: fetcher, maxItems: maxItems),
            fetcher, player)
}

private func titles(_ s: CarPlayScreen) -> [String] { s.sections.flatMap { $0.rows.map(\.title) } }

// A log in its own file, and the events in it without their timestamps.
func makeLog() -> PlaybackLog {
    PlaybackLog(fileURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("carplay-\(UUID().uuidString).log"))
}

func loggedEvents(_ log: PlaybackLog) -> [String] {
    log.contents().split(separator: "\n").map { String($0.drop { $0 != " " }.dropFirst()) }
}

@MainActor
struct CarPlayContentModelTests {
    @Test func eachActionLogsOneLineWithThePauseStateAndResult() async {
        let log = makeLog()
        defer { try? FileManager.default.removeItem(at: log.fileURL) }
        let (_, fetcher, player) = rig(cached: ["a1"])
        let model = CarPlayContentModel(trackFetcher: fetcher, playbackLog: log)
        player.queued = [track("a1", artist: "Abba", album: "Arrival")]
        player.isPaused = true
        await model.perform(.play)
        await model.perform(.pause)
        player.fillFails = true
        await model.perform(.playFor(1800))
        await model.perform(.open(.albums(artist: "Abba")))
        await model.perform(.requestClearQueue)
        await model.perform(.none)
        #expect(loggedEvents(log) == [
            "carplay action play paused=yes->no queued=1 ok, opening Now Playing",
            "carplay action pause paused=no->yes queued=1 ok",
            "carplay action play-for paused=yes->yes queued=1 failed",
        ])
    }

    @Test func theActionLogNamesNoArtistAlbumOrTitle() async {
        let log = makeLog()
        defer { try? FileManager.default.removeItem(at: log.fileURL) }
        let (_, fetcher, _) = rig(cached: ["a1", "a2"])
        let model = CarPlayContentModel(trackFetcher: fetcher, playbackLog: log)
        await model.perform(.playAlbum(artist: "Abba", album: "Arrival"))
        await model.perform(.playTrack(sha1: "a1"))
        let events = loggedEvents(log)
        #expect(events.count == 2)
        #expect(events.first?.hasPrefix("carplay action play-album ") == true)
        #expect(events.last?.hasPrefix("carplay action play-track a1 ") == true)
        for name in ["Abba", "Arrival", "Ta1", "Ta2"] {
            #expect(!log.contents().contains(name))
        }
    }

    @Test func refreshingTheListsLogsNothing() {
        let log = makeLog()
        defer { try? FileManager.default.removeItem(at: log.fileURL) }
        let (_, fetcher, _) = rig(cached: ["a1"])
        let model = CarPlayContentModel(trackFetcher: nil, playbackLog: log)
        let refresher = CarPlayRefresher(model: model, playbackLog: log) { _, _ in }
        refresher.attach(trackFetcher: fetcher)
        refresher.refresh()
        refresher.limitsChanged()
        refresher.detach()
        #expect(loggedEvents(log).isEmpty)
    }

    @Test func listLimitDeterminesMode() {
        #expect(CarPlayMode.from(listsLimited: false) == .parked)
        #expect(CarPlayMode.from(listsLimited: true) == .driving)
    }

    @Test func onlyModeChangesSwitchScreens() {
        #expect(CarPlayMode.parked.transition(listsLimited: false) == nil)
        #expect(CarPlayMode.parked.transition(listsLimited: true) == .driving)
        #expect(CarPlayMode.driving.transition(listsLimited: true) == nil)
        #expect(CarPlayMode.driving.transition(listsLimited: false) == .parked)
    }

    @Test func noClientShowsConnecting() {
        let model = CarPlayContentModel(trackFetcher: nil)
        #expect(model.screen(for: .letters).emptyMessage == "Connecting…")
        #expect(model.queueScreen().emptyMessage == "Connecting…")
        #expect(model.screen(for: .actions).emptyMessage == "Connecting…")
    }

    @Test func actionsDispatchAndClearRequiresConfirmation() async {
        let fetcher = RecordingFetcher(withServer: OfflineServer())
        fetcher.audioPlayer.player = FakePlayer()
        fetcher.cachedTrackSHA1s = ["a1"]
        let model = CarPlayContentModel(trackFetcher: fetcher)
        let screen = model.screen(for: .actions)
        #expect(titles(screen) == ["Play Random", "Play New Random", "Shuffle Queue",
                                   "Play For…", "Play Until…", "Clear Queue"])
        let actions = screen.sections.flatMap { $0.rows.map(\.action) }
        #expect(actions == [.playRandom, .playNewRandom, .shuffle, .open(.playFor),
                            .open(.playUntil), .requestClearQueue])
        for action in actions { await model.perform(action) }
        #expect(fetcher.calls == ["random", "new", "shuffle"])
        #expect(fetcher.deadlines.isEmpty)
        await model.perform(.confirmedClearQueue)
        #expect(fetcher.calls == ["random", "new", "shuffle", "clear"])
    }

    @Test func offlineWithoutDownloadsBlocksStalePicks() async {
        let fetcher = RecordingFetcher(withServer: OfflineServer())
        fetcher.audioPlayer.player = FakePlayer()
        let model = CarPlayContentModel(trackFetcher: fetcher)
        #expect(titles(model.screen(for: .actions)) == ["Shuffle Queue", "Clear Queue"])
        await model.perform(.playRandom)
        await model.perform(.playNewRandom)
        await model.perform(.playFor(1800))
        await model.perform(.playUntil(.distantFuture))
        #expect(fetcher.calls.isEmpty)
        #expect(fetcher.deadlines.isEmpty)
    }

    @Test func presetsUseTapTimeAndNextWholeHours() async {
        let fetcher = RecordingFetcher(withServer: OfflineServer())
        fetcher.audioPlayer.player = FakePlayer()
        fetcher.cachedTrackSHA1s = ["a1"]
        let model = CarPlayContentModel(trackFetcher: fetcher)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let midnight = Date(timeIntervalSince1970: 86400)
        let now = midnight.addingTimeInterval(-900)
        let tap = now.addingTimeInterval(45)
        let durations = model.screen(for: .playFor, now: now)
        #expect(titles(durations) == ["30m", "1h", "2h", "3h"])
        for row in durations.sections.flatMap(\.rows) { await model.perform(row.action, now: tap) }
        #expect(fetcher.deadlines == [1800, 3600, 7200, 10800].map { tap.addingTimeInterval($0) })

        fetcher.deadlines = []
        let until = model.screen(for: .playUntil, now: now, calendar: calendar)
        for row in until.sections.flatMap(\.rows) { await model.perform(row.action, now: tap) }
        #expect(fetcher.deadlines == [0, 3600, 7200, 10800].map { midnight.addingTimeInterval($0) })
        let onHour = model.screen(for: .playUntil, now: midnight, calendar: calendar)
        #expect(onHour.sections.first?.rows.first?.action == .playUntil(midnight.addingTimeInterval(3600)))
    }

    private func playForeverRows(_ model: CarPlayContentModel) -> [CarPlayRow] {
        model.screen(for: .actions).sections.flatMap(\.rows).filter { $0.title.hasPrefix("Play Forever") }
    }

    private func queue(playForever: Bool?) -> PlayingQueue {
        PlayingQueue(isPaused: false, tracks: [], playingTrackDuration: nil,
                     playingTrackPosition: nil, playForever: playForever)
    }

    @Test func playForeverRowFollowsTheSettingAndSendsTheOpposite() async throws {
        let rig = try PlayForeverLocalTests().makeRig(downloaded: ["a"])
        defer { rig.tearDown() }
        rig.fetcher.cachedTrackSHA1s = ["a"]
        try rig.fetcher.watch(queue: .local)
        let model = CarPlayContentModel(trackFetcher: rig.fetcher)

        for (isOn, title) in [(false, "Play Forever: Off"), (true, "Play Forever: On")] {
            rig.fetcher.update(playingQueue: queue(playForever: isOn))
            #expect(playForeverRows(model).map(\.title) == [title])
            #expect(playForeverRows(model).map(\.action) == [.setPlayForever(!isOn)])
        }
        #expect(Array(titles(model.screen(for: .actions)).suffix(3))
                == ["Play Until…", "Play Forever: On", "Clear Queue"])
        #expect(await model.perform(.setPlayForever(true)))
        #expect(rig.queue.playForever)
        #expect(await model.perform(.setPlayForever(false)))
        #expect(!rig.queue.playForever)

        // a server too old to have it
        rig.fetcher.update(playingQueue: queue(playForever: nil))
        #expect(playForeverRows(model).isEmpty)
    }

    @Test func playForeverRowWithNothingToPickIsShownOnlyWhileOn() {
        let fetcher = makeFetcher()
        let model = CarPlayContentModel(trackFetcher: fetcher)
        fetcher.update(playingQueue: queue(playForever: false))
        #expect(playForeverRows(model).isEmpty)
        fetcher.update(playingQueue: queue(playForever: true))
        #expect(titles(model.screen(for: .actions))
                == ["Shuffle Queue", "Play Forever: On", "Clear Queue"])
    }

    @Test func playForeverChangedElsewhereRedrawsActions() async {
        let (model, fetcher, _) = rig(cached: ["a1"])
        fetcher.update(playingQueue: queue(playForever: false))
        var updates: [CarPlayScreen] = []
        let refresher = CarPlayRefresher(model: model, delay: .zero) { list, screen in
            if list == .actions { updates.append(screen) }
        }
        refresher.attach(trackFetcher: fetcher)
        updates = []
        fetcher.update(playingQueue: queue(playForever: true))
        await refresher.pending?.value
        #expect(updates.count == 1)
        #expect(updates.first.map(titles)?.contains("Play Forever: On") == true)
        refresher.detach()
    }

    @Test func switchingPlayForeverOffKeepsTheCurrentSongPlaying() async throws {
        let rig = try PlayForeverLocalTests().makeRig(downloaded: ["a", "b"])
        defer { rig.tearDown() }
        rig.player.play(sha1Hash: "a")
        rig.queue.playForever = true
        try rig.fetcher.watch(queue: .local)
        rig.fetcher.update(playingQueue: queue(playForever: true))
        let model = CarPlayContentModel(trackFetcher: rig.fetcher)

        let action = try #require(playForeverRows(model).first?.action)
        #expect(await model.perform(action))

        #expect(!rig.queue.playForever)
        #expect(rig.playing == "a")
        #expect(!rig.player.isPaused)
    }

    @Test func aPlayForPresetSwitchesPlayForeverOff() async throws {
        let rig = try PlayForeverLocalTests().makeRig(downloaded: ["a"])
        defer { rig.tearDown() }
        rig.fetcher.cachedTrackSHA1s = ["a"]
        rig.queue.playForever = true
        try rig.fetcher.watch(queue: .local)
        rig.fetcher.update(playingQueue: queue(playForever: true))
        let model = CarPlayContentModel(trackFetcher: rig.fetcher)

        let preset = try #require(model.screen(for: .playFor).sections.first?.rows.first)
        #expect(await model.perform(preset.action))

        for _ in 0..<250 where rig.queue.playForever || rig.playing == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!rig.queue.playForever)
        #expect(rig.playing == "a")
    }

    // A server in reach, so every track can be played; `downloaded` ones have
    // files. The player is a fake, so nothing is loaded or heard.
    private func onlineRig(downloaded: [String])
        -> (model: CarPlayContentModel, fetcher: TrackFetcher, player: FakeAudioPlayer, queue: AsyncAudioPlayer)
    {
        let fetcher = TrackFetcher(withServer: OfflineServer(url: "http://jukebox.invalid", hasServer: true))
        let tracks = ["a", "b", "c", "d"].map { makeTrack($0) }
        fetcher.allTracks = tracks
        fetcher.trackMap = Dictionary(uniqueKeysWithValues: tracks.map { ($0.SHA1, $0) })
        fetcher.catalog.update(trackMap: fetcher.trackMap)
        fetcher.catalog.setLocalTracks(FakeLocalTracks(Dictionary(uniqueKeysWithValues: downloaded.map {
            ($0, URL(fileURLWithPath: "/tmp/\($0).mp3"))
        })))
        fetcher.cachedTrackSHA1s = Set(downloaded)
        let player = FakeAudioPlayer()
        player.retainedFetcher = fetcher
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        let queue = AsyncAudioPlayer(player: player, fetcher: fetcher, history: history)
        fetcher.add(queueType: .local, withPlayer: queue)
        fetcher.queueType = .local
        fetcher.audioPlayer.player = queue
        return (CarPlayContentModel(trackFetcher: fetcher), fetcher, player, queue)
    }

    private var pickActions: [CarPlayAction] {
        [.playRandom, .playNewRandom, .playFor(1800), .playUntil(Date(timeIntervalSinceNow: 1800))]
    }

    @Test func carPlayPicksOnlyDownloads() async {
        for action in pickActions {
            // random: repeat, so a stream can't be missed by luck
            for _ in 0..<20 {
                let rig = onlineRig(downloaded: ["b"])
                #expect(await rig.model.perform(action), "\(action)")
                #expect(rig.player.trackQueue == ["b"], "\(action)")
            }
        }
    }

    @Test func withNothingDownloadedCarPlayPicksStreams() async {
        for action in pickActions {
            let rig = onlineRig(downloaded: [])
            #expect(await rig.model.perform(action), "\(action)")
            #expect(!rig.player.trackQueue.isEmpty, "\(action)")
        }
    }

    @Test func withEveryDownloadQueuedCarPlayQueuesNoStream() async {
        let rig = onlineRig(downloaded: ["a", "b"])
        rig.player.trackQueue = ["a", "b"]
        for action in pickActions {
            rig.fetcher.dismissError()
            let picksOne = action == .playRandom || action == .playNewRandom
            let succeeded = await rig.model.perform(action)
            // a random pick may repeat a queued download, as before
            if action != .playRandom {
                #expect(succeeded == !picksOne, "\(action)")
                #expect((rig.fetcher.userError != nil) == picksOne, "\(action)")
            }
            #expect(Set(rig.player.trackQueue) == ["a", "b"], "\(action)")
        }
    }

    @Test func thePhonesPicksCanStillBeStreams() async {
        let rig = onlineRig(downloaded: ["a", "b"])
        rig.player.trackQueue = ["a", "b"]
        #expect(await rig.fetcher.playNewRandomTrack().value)
        #expect(rig.player.trackQueue.count == 3)
        #expect(await rig.fetcher.playUntil(date: Date(timeIntervalSinceNow: 1800)).value)
        #expect(Set(rig.player.trackQueue) == ["a", "b", "c", "d"])

        var randomPicks = Set<String>()
        for _ in 0..<100 {
            rig.player.trackQueue = []
            #expect(await rig.fetcher.playRandomTrack().value)
            randomPicks.formUnion(rig.player.trackQueue)
        }
        #expect(!randomPicks.isDisjoint(with: ["c", "d"]))
    }

    @Test func emptyCacheShowsNoDownloads() {
        let (model, _, _) = rig(cached: [])
        #expect(model.screen(for: .letters).emptyMessage == "No downloaded tracks")
    }

    @Test func onlyCachedArtistsAndLettersAppear() {
        let (model, _, _) = rig(cached: ["a1", "c1", "n1"])
        #expect(titles(model.screen(for: .letters)) == ["A", "C", "#"])
        #expect(titles(model.screen(for: .artists(letter: "A"))) == ["Abba"])
        #expect(titles(model.screen(for: .artists(letter: "B"))).isEmpty)
        #expect(titles(model.screen(for: .artists(letter: "#"))) == ["99 Ballons"])
    }

    @Test func onlyCachedAlbumsAndTracksAppear() {
        let (model, _, _) = rig(cached: ["a1"])
        #expect(titles(model.screen(for: .albums(artist: "Abba"))) == ["Arrival"])
        let tracks = model.screen(for: .tracks(artist: "Abba", album: "Arrival"))
        #expect(titles(tracks) == ["Play album", "Queue album", "Ta1"])
    }

    @Test func listsStayWithinTheItemLimit() {
        let (model, _, _) = rig(cached: ["a1", "a2", "a3", "b1", "c1"], maxItems: 1)
        #expect(titles(model.screen(for: .tracks(artist: "Abba", album: "Arrival"))) == ["Play album"])
        #expect(titles(model.screen(for: .albums(artist: "Abba"))) == ["Arrival"])
        #expect(titles(model.screen(for: .letters)) == ["A"])
    }

    @Test func aChangedItemLimitRebuildsTheLists() {
        let car = CarLimit()
        let (_, fetcher, _) = rig(cached: ["a1", "b1", "c1"])
        let model = CarPlayContentModel(trackFetcher: fetcher, maxItems: car.items)
        var shown: [CarPlayList: CarPlayScreen] = [:]
        let refresher = CarPlayRefresher(model: model, delay: .zero) { list, screen in shown[list] = screen }
        refresher.attach(trackFetcher: fetcher)
        #expect(shown[.library].map(titles) == ["A", "B", "C"])

        car.items = 2
        refresher.limitsChanged()
        #expect(shown[.library].map(titles) == ["A", "B"])
        #expect(shown[.actions].map { titles($0).count } == 2)
        refresher.detach()
    }

    @Test func playAlbumClearsThenQueues() async {
        let (model, _, player) = rig(cached: ["a1", "a2"])
        let ok = await model.perform(.playAlbum(artist: "Abba", album: "Arrival"))
        #expect(ok)
        #expect(player.calls == ["clear", "tracks:a1,a2"])
    }

    @Test func queueAlbumDoesNotClear() async {
        let (model, _, player) = rig(cached: ["a1", "a2"])
        await model.perform(.queueAlbum(artist: "Abba", album: "Arrival"))
        #expect(player.calls == ["tracks:a1,a2"])
    }

    @Test func tappingTrackQueuesIt() async {
        let (model, _, player) = rig(cached: ["b1"])
        await model.perform(.playTrack(sha1: "b1"))
        #expect(player.calls == ["track:b1"])
    }

    private let starting: [CarPlayAction] = [
        .playTrack(sha1: "a1"), .playAlbum(artist: "Abba", album: "Arrival"),
        .queueAlbum(artist: "Abba", album: "Arrival"), .playRandom, .playNewRandom,
        .playFor(1800), .playUntil(.distantFuture), .play,
    ]

    @Test func startingMusicFromSilenceAsksForNowPlaying() async {
        for action in starting {
            let (model, _, player) = rig(cached: ["a1", "a2"])
            player.pick = makeTrack("a1")
            if action == .play {
                player.queued = [makeTrack("a1")]
                player.isPaused = true
            }
            let outcome = await model.outcome(of: action)
            #expect(outcome == CarPlayOutcome(succeeded: true, showNowPlaying: true), "\(action)")
        }
    }

    @Test func addingToPlayingMusicStaysPutExceptPlayAlbum() async {
        for action in starting {
            let (model, _, player) = rig(cached: ["a1", "a2"])
            player.pick = makeTrack("a1")
            player.queued = [makeTrack("b1")]
            let outcome = await model.outcome(of: action)
            let replaces = action == .playAlbum(artist: "Abba", album: "Arrival")
            #expect(outcome == CarPlayOutcome(succeeded: true, showNowPlaying: replaces), "\(action)")
        }
    }

    // a paused queue is silence too
    @Test func addingToAPausedQueueAsksForNowPlaying() async {
        let (model, _, player) = rig(cached: ["a1"])
        player.queued = [makeTrack("b1")]
        player.isPaused = true
        #expect(await model.outcome(of: .playTrack(sha1: "a1")).showNowPlaying)
    }

    @Test func aFailedPickOrFillReturnsFalseAndStaysPut() async {
        let (model, fetcher, player) = rig(cached: ["a1"])
        player.fillFails = true
        for action in [CarPlayAction.playRandom, .playNewRandom, .playFor(1800),
                       .playUntil(.distantFuture)] {
            fetcher.dismissError()
            let outcome = await model.outcome(of: action)
            #expect(outcome == CarPlayOutcome(succeeded: false, showNowPlaying: false), "\(action)")
            #expect(fetcher.userError != nil)
            #expect(await model.perform(action) == false)
        }
        let missing = await model.outcome(of: .playAlbum(artist: "Nobody", album: nil))
        #expect(!missing.showNowPlaying)
    }

    @Test func aFillThatAddsNothingStaysPut() async {
        let (model, _, _) = rig(cached: ["a1"])
        #expect(!(await model.outcome(of: .playFor(1800)).showNowPlaying))
    }

    @Test func otherActionsNeverAskForNowPlaying() async {
        for action in [CarPlayAction.pause, .shuffle, .confirmedClearQueue, .requestClearQueue,
                       .setPlayForever(true), .setPlayForever(false), .open(.playFor), .none] {
            for paused in [false, true] {
                let (model, _, player) = rig(cached: ["a1"])
                player.queued = [makeTrack("a1")]
                player.isPaused = paused
                #expect(!(await model.outcome(of: action).showNowPlaying), "\(action)")
            }
        }
    }

    @Test func nowPlayingIsNotPushedTwice() {
        #expect(CarPlayNowPlayingPlan.plan(isOnTop: true, isInStack: true) == .stay)
        #expect(CarPlayNowPlayingPlan.plan(isOnTop: false, isInStack: true) == .popTo)
        #expect(CarPlayNowPlayingPlan.plan(isOnTop: false, isInStack: false) == .push)
    }

    @Test func queueRowsReflectPlayingQueue() {
        let (model, fetcher, _) = rig(cached: [])
        #expect(model.queueScreen().emptyMessage == "Queue is empty")
        fetcher.currentTrack = track("b1", artist: "Beck", album: "Odelay")
        fetcher.pendingTracks = [track("c1", artist: "Cher", album: "Believe")]
        let s = model.queueScreen()
        #expect(titles(s) == ["Pause", "Tb1", "Tc1"])
        #expect(s.sections[0].rows.map(\.subtitle) == [nil, "Now playing · Beck", "Cher"])
        #expect(s.sections[0].rows.map(\.action) == [.pause, .none, .none])
    }

    private func playingQueue(paused: Bool, _ tracks: [AudioTrack]) -> PlayingQueue {
        PlayingQueue(isPaused: paused, tracks: tracks, playingTrackDuration: nil, playingTrackPosition: nil)
    }

    @Test func playPauseRowAndCurrentSongFollowThePauseState() {
        let (model, fetcher, _) = rig(cached: [])
        let songs = [track("b1", artist: "Beck", album: "Odelay")]

        fetcher.update(playingQueue: playingQueue(paused: true, songs))
        var rows = model.queueScreen().sections.flatMap(\.rows)
        #expect(rows.map(\.title) == ["Play", "Tb1"])
        #expect(rows.map(\.action) == [.play, .none])
        #expect(rows.last?.subtitle == "Paused · Beck")

        fetcher.update(playingQueue: playingQueue(paused: false, songs))
        rows = model.queueScreen().sections.flatMap(\.rows)
        #expect(rows.map(\.title) == ["Pause", "Tb1"])
        #expect(rows.map(\.action) == [.pause, .none])
        #expect(rows.last?.subtitle == "Now playing · Beck")
    }

    @Test func emptyQueueHasNoPlayRow() {
        let (model, fetcher, _) = rig(cached: [])
        fetcher.update(playingQueue: playingQueue(paused: true, []))
        #expect(model.queueScreen().sections.isEmpty)
        #expect(model.queueScreen().emptyMessage == "Queue is empty")
    }

    @Test func playAndPauseRowsDoNotToggleAStaleState() async {
        let (model, _, player) = rig(cached: [])
        player.isPaused = true
        #expect(await model.perform(.play))
        #expect(!player.isPaused)
        #expect(player.calls == ["resume"])

        #expect(await model.perform(.pause))
        #expect(player.isPaused)
        #expect(player.calls == ["resume", "pause"])

        // a Pause row drawn before the player was paused elsewhere
        #expect(await model.perform(.pause))
        #expect(player.isPaused)
        #expect(player.calls == ["resume", "pause"])
    }

    @Test func playPauseRowCountsTowardsTheItemLimit() {
        let (model, fetcher, _) = rig(cached: [], maxItems: 3)
        fetcher.currentTrack = track("a1", artist: "Abba", album: "Arrival")
        fetcher.pendingTracks = ["a2", "a3", "b1"].map { track($0, artist: "Abba", album: "Arrival") }
        #expect(titles(model.queueScreen()) == ["Pause", "Ta1", "Ta2"])
    }

    @Test func aPauseMadeElsewhereRedrawsTheQueue() async {
        let (model, fetcher, _) = rig(cached: ["a1"])
        let songs = [track("a1", artist: "Abba", album: "Arrival")]
        fetcher.update(playingQueue: playingQueue(paused: false, songs))
        var updates: [CarPlayList: CarPlayScreen] = [:]
        let refresher = CarPlayRefresher(model: model, delay: .zero) { list, screen in updates[list] = screen }
        refresher.attach(trackFetcher: fetcher)
        updates = [:]
        fetcher.update(playingQueue: playingQueue(paused: true, songs))
        await refresher.pending?.value
        #expect(updates[.queue].map(titles) == ["Play", "Ta1"])
        #expect(updates[.upNext].map(titles) == ["Play", "Ta1"])
        refresher.detach()
    }

    @Test func aPlaybackProblemReplacesTheCurrentSongsStateAndClears() {
        let (model, fetcher, _) = rig(cached: [])
        let songs = [track("b1", artist: "Beck", album: "Odelay"),
                     track("c1", artist: "Cher", album: "Believe")]
        fetcher.update(playingQueue: playingQueue(paused: true, songs))
        fetcher.playbackProblem = .serverUnreachable
        let rows = model.queueScreen().sections.flatMap(\.rows)
        #expect(rows.map(\.title) == ["Play", "Tb1", "Tc1"])
        #expect(rows.map(\.action) == [.play, .none, .none])
        #expect(rows.map(\.subtitle) == [nil, "Server unreachable · Beck", "Cher"])

        fetcher.playbackProblem = nil
        #expect(model.queueScreen().sections.flatMap(\.rows).map(\.subtitle) == [nil, "Paused · Beck", "Cher"])
    }

    @Test func aProblemAlertsOnceUntilItClearsOrChanges() async {
        let (model, fetcher, _) = rig(cached: ["a1"])
        var alerts: [String] = []
        var queue: CarPlayScreen?
        let refresher = CarPlayRefresher(model: model, delay: .zero, alert: { alerts.append($0) }) { list, screen in
            if list == .queue { queue = screen }
        }
        // already there when the client is attached, with nothing queued
        fetcher.playbackProblem = .serverUnreachable
        refresher.attach(trackFetcher: fetcher)
        #expect(alerts == ["Server unreachable"])

        refresher.refresh()
        fetcher.pendingTracks = [track("a1", artist: "Abba", album: "Arrival")]
        await refresher.pending?.value
        refresher.limitsChanged()
        #expect(alerts == ["Server unreachable"])

        fetcher.playbackProblem = nil
        await refresher.pending?.value
        fetcher.playbackProblem = .serverUnreachable
        await refresher.pending?.value
        #expect(alerts == ["Server unreachable", "Server unreachable"])

        fetcher.playbackProblem = .repeatedFailures
        await refresher.pending?.value
        #expect(alerts.count == 3)
        #expect(alerts.last == "Several tracks couldn't be played")
        #expect(queue != nil)
        refresher.detach()
    }

    @Test func noProblemIsReportedAfterDetachingOrFromAReplacedClient() async {
        let (model, first, _) = rig(cached: ["a1"])
        let second = makeFetcher()
        var alerts: [String] = []
        let refresher = CarPlayRefresher(model: model, delay: .zero, alert: { alerts.append($0) }) { _, _ in }
        refresher.attach(trackFetcher: first)
        refresher.attach(trackFetcher: second)
        first.playbackProblem = .serverUnreachable
        #expect(refresher.pending == nil)
        #expect(alerts.isEmpty)

        // detached with the refresh already scheduled
        second.playbackProblem = .serverUnreachable
        let scheduled = refresher.pending
        refresher.detach()
        await scheduled?.value
        second.playbackProblem = nil
        second.playbackProblem = .repeatedFailures
        #expect(refresher.pending == nil)
        #expect(alerts.isEmpty)
    }

    @Test func lettersScreenIsFastForALargeLibrary() {
        let tracks = (0..<10_000).map { track("s\($0)", artist: "Artist \($0 % 1_000)", album: "Album") }
        let fetcher = makeFetcher(tracks: tracks)
        fetcher.artists = Array(tracks.prefix(1_000))
        fetcher.cachedTrackSHA1s = Set(tracks.map(\.SHA1))
        let model = CarPlayContentModel(trackFetcher: fetcher)
        let clock = ContinuousClock()
        var screen: CarPlayScreen?
        // best of several, so a busy test machine does not decide the result
        let best = (0..<5).map { _ in clock.measure { screen = model.screen(for: .letters) } }.min()!
        #expect(screen?.sections.first?.rows.first?.subtitle == "1000 artists")
        #expect(best < .milliseconds(50))
    }

    @Test func identicalRefreshCausesNoTemplateUpdate() async {
        let (model, fetcher, _) = rig(cached: ["a1"])
        var updates: [CarPlayList] = []
        let refresher = CarPlayRefresher(model: model, delay: .zero) { list, _ in updates.append(list) }
        fetcher.pendingTracks = [track("c1", artist: "Cher", album: "Believe")]
        refresher.attach(trackFetcher: fetcher)
        #expect(updates == [.actions, .queue, .upNext, .library])

        updates = []
        // changed and changed back before the refresh runs
        fetcher.pendingTracks = []
        fetcher.pendingTracks = [track("c1", artist: "Cher", album: "Believe")]
        #expect(refresher.pending != nil)
        await refresher.pending?.value
        #expect(updates.isEmpty)
        #expect(refresher.libraryBuilds == 1)

        refresher.forget(.upNext)
        refresher.refresh()
        #expect(updates == [.upNext])
    }

    @Test func changesAreCoalescedAndLibraryFollowsDownloads() async {
        let (model, fetcher, _) = rig(cached: ["a1"])
        var updates: [CarPlayList] = []
        let refresher = CarPlayRefresher(model: model, delay: .zero) { list, _ in updates.append(list) }
        refresher.attach(trackFetcher: fetcher)

        updates = []
        fetcher.currentTrack = track("b1", artist: "Beck", album: "Odelay")
        fetcher.pendingTracks = [track("c1", artist: "Cher", album: "Believe")]
        #expect(updates.isEmpty)
        await refresher.pending?.value
        #expect(updates == [.queue, .upNext])
        #expect(refresher.libraryBuilds == 1)

        updates = []
        fetcher.cachedTrackSHA1s = ["a1", "b1"]
        await refresher.pending?.value
        #expect(updates == [.library])
        #expect(refresher.libraryBuilds == 2)

        // a catalog reload
        fetcher.artists = fetcher.artists.filter { $0.Artist != "Beck" }
        await refresher.pending?.value
        #expect(refresher.libraryBuilds == 3)

        updates = []
        fetcher.currentTrack = nil
        refresher.detach()
        #expect(refresher.pending == nil)
        #expect(updates.isEmpty)
    }
}

@MainActor
private final class CarLimit { var items = 100 }

@MainActor
private final class Screens {
    var changes: [String] = []
    var nowPlayingIsUp = false
    lazy var driving = CarPlayDriving(openNowPlaying: { [unowned self] in
        if nowPlayingIsUp { return false }
        nowPlayingIsUp = true
        changes.append("nowPlaying")
        return true
    }, returnToTabs: { [unowned self] in
        nowPlayingIsUp = false
        changes.append("tabs")
    })

    func play(_ fetcher: TrackFetcher, paused: Bool = false, _ shas: [String] = ["a1"]) async {
        fetcher.update(playingQueue: PlayingQueue(isPaused: paused, tracks: shas.map { makeTrack($0) },
                                                  playingTrackDuration: nil, playingTrackPosition: nil))
        await driving.pending?.value
    }
}

@MainActor
struct CarPlayDrivingTests {
    @Test func limitedWithNothingPlayingKeepsTheTabsUntilPlaybackStarts() async {
        let screens = Screens()
        let fetcher = makeFetcher()
        screens.driving.attach(trackFetcher: fetcher)
        screens.driving.setListsLimited(true)
        await screens.play(fetcher, paused: true)
        await screens.play(fetcher, [])
        #expect(screens.changes.isEmpty)

        await screens.play(fetcher)
        #expect(screens.changes == ["nowPlaying"])
    }

    @Test func limitedWhilePlayingShowsNowPlayingAtOnce() async {
        let screens = Screens()
        let fetcher = makeFetcher()
        screens.driving.attach(trackFetcher: fetcher)
        await screens.play(fetcher)
        #expect(screens.changes.isEmpty)
        screens.driving.setListsLimited(true)
        #expect(screens.changes == ["nowPlaying"])
    }

    @Test func pausesAndRepeatedUpdatesChangeNothing() async {
        let screens = Screens()
        let fetcher = makeFetcher()
        screens.driving.attach(trackFetcher: fetcher)
        await screens.play(fetcher)
        screens.driving.setListsLimited(true)
        // the user goes back to the tabs
        screens.nowPlayingIsUp = false
        screens.driving.setListsLimited(true)
        await screens.play(fetcher)
        await screens.play(fetcher, paused: true)
        await screens.play(fetcher)
        await screens.play(fetcher, [])
        await screens.play(fetcher, ["b1"])
        #expect(screens.changes == ["nowPlaying"])
    }

    @Test func liftingTheLimitLeavesOnlyWhatDrivingOpened() async {
        let screens = Screens()
        let fetcher = makeFetcher()
        screens.driving.attach(trackFetcher: fetcher)
        screens.driving.setListsLimited(true)
        screens.driving.setListsLimited(false)
        #expect(screens.changes.isEmpty)
        // playback after the limit is lifted opens nothing
        await screens.play(fetcher)
        #expect(screens.changes.isEmpty)

        screens.driving.setListsLimited(true)
        screens.driving.setListsLimited(false)
        #expect(screens.changes == ["nowPlaying", "tabs"])

        // the user had opened it
        screens.changes = []
        screens.nowPlayingIsUp = true
        screens.driving.setListsLimited(true)
        screens.driving.setListsLimited(false)
        #expect(screens.changes.isEmpty)
    }

    @Test func aReplacementClientIsFollowedAndDisconnectStops() async {
        let screens = Screens()
        let first = makeFetcher()
        let second = makeFetcher()
        screens.driving.attach(trackFetcher: first)
        screens.driving.setListsLimited(true)
        screens.driving.attach(trackFetcher: second)
        await screens.play(first)
        #expect(screens.changes.isEmpty)
        await screens.play(second)
        #expect(screens.changes == ["nowPlaying"])

        let gone = Screens()
        let third = makeFetcher()
        gone.driving.attach(trackFetcher: third)
        gone.driving.setListsLimited(true)
        gone.driving.detach()
        await gone.play(third)
        #expect(gone.changes.isEmpty)
    }

    // before the phone's queue is read, the fetcher still holds the server's
    @Test func theServersQueueIsNotThePhonesPlayback() async throws {
        let screens = Screens()
        let fetcher = makeFetcher()
        fetcher.queues[.local] = FakePlayer()
        fetcher.queueType = .remote
        await screens.play(fetcher)
        screens.driving.attach(trackFetcher: fetcher)
        screens.driving.setListsLimited(true)
        try fetcher.watch(queue: .local)
        await screens.driving.pending?.value
        #expect(screens.changes.isEmpty)
    }
}

struct CarPlayPushPlanTests {
    @Test func pushesBelowTheDepthLimit() {
        for depth in 1...4 {
            #expect(CarPlayPushPlan.plan(stackDepth: depth) == .push)
        }
    }

    // tab bar, artists, albums, tracks, Now Playing: Up Next would be the sixth
    @Test func popsToRootAtTheDepthLimit() {
        #expect(CarPlayPushPlan.maxStackDepth == 5)
        #expect(CarPlayPushPlan.plan(stackDepth: 5) == .popToRootThenPush)
        #expect(CarPlayPushPlan.plan(stackDepth: 6) == .popToRootThenPush)
    }
}
