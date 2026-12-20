import Foundation
import Testing
@testable import DJukeboxClient

@MainActor
private final class FakePlayer: AsyncAudioPlayerType {
    var isPaused = false
    var playingTrackPosition: TimeInterval { 0 }
    var calls: [String] = []

    func playTrack(withHash hash: String) async throws -> AudioTrack {
        calls.append("track:\(hash)"); return makeTrack(hash)
    }
    func playTracks(_ tracks: [AudioTrack]) async throws -> Bool {
        calls.append("tracks:" + tracks.map(\.SHA1).joined(separator: ",")); return true
    }
    func clearPlayingQueue() async throws -> Bool { calls.append("clear"); return true }
    func stopPlayingTrack(withHash hash: String, atIndex index: Int) async throws -> Bool { true }
    func movePlayingTrack(withHash hash: String, fromIndex: Int, toIndex: Int) async throws -> PlayingQueue {
        PlayingQueue(isPaused: false, tracks: [], playingTrackDuration: nil, playingTrackPosition: nil)
    }
    func listPlayingQueue() async throws -> PlayingQueue {
        PlayingQueue(isPaused: false, tracks: [], playingTrackDuration: nil, playingTrackPosition: nil)
    }
    func update(with runtimeState: RuntimeState) {}
    func playRandomTrack() async throws -> AudioTrack { throw AudioPlayerError.noTrackAvailable }
    func playRandomTrack(forArtist artist: String) async throws -> AudioTrack { throw AudioPlayerError.noTrackAvailable }
    func playNewRandomTrack() async throws -> AudioTrack { throw AudioPlayerError.noTrackAvailable }
    func playNewRandomTrack(forArtist artist: String) async throws -> AudioTrack { throw AudioPlayerError.noTrackAvailable }
    func pausePlaying() async throws -> Bool { true }
    func resumePlaying() async throws -> Bool { true }
    func shuffleQueue() {}
    func playUntil(date: Date) async throws -> PlayingQueue {
        PlayingQueue(isPaused: false, tracks: [], playingTrackDuration: nil, playingTrackPosition: nil)
    }
}

private func track(_ sha: String, artist: String, album: String?, number: String? = nil) -> AudioTrack {
    AudioTrack(Credit: artist, Artist: artist, Album: album, Conductor: nil,
               Title: "T\(sha)", Filename: "\(sha).mp3", SHA1: sha, Duration: "0:01:00",
               AudioBitrate: nil, SampleRate: nil, TrackNumber: number,
               Genre: nil, Year: nil, OriginalDate: nil)
}

@MainActor
private func rig(cached: Set<String>, maxItems: Int = 100, maxSections: Int = 20)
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
    return (CarPlayContentModel(trackFetcher: fetcher, maxItems: maxItems, maxSections: maxSections),
            fetcher, player)
}

private func titles(_ s: CarPlayScreen) -> [String] { s.sections.flatMap { $0.rows.map(\.title) } }

@MainActor
struct CarPlayContentModelTests {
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

    @Test func limitsTrimRowsAndSections() {
        let (model, _, _) = rig(cached: ["a1", "a2", "a3", "b1", "c1"], maxItems: 1, maxSections: 2)
        // 3 letters, 1 item per section cap, 2 sections max -> first letter only fits per section
        let s = model.screen(for: .artists(letter: "A"))
        #expect(s.sections.count <= 2)
        #expect(s.sections.allSatisfy { $0.rows.count <= 1 })
        let t = model.screen(for: .tracks(artist: "Abba", album: "Arrival"))
        #expect(t.sections.count == 2)
        #expect(titles(t) == ["Play album", "Queue album"])
        #expect(model.screen(for: .letters).sections.flatMap(\.rows).count == 1)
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

    @Test func queueRowsReflectPlayingQueue() {
        let (model, fetcher, _) = rig(cached: [])
        #expect(model.queueScreen().emptyMessage == "Queue is empty")
        fetcher.currentTrack = track("b1", artist: "Beck", album: "Odelay")
        fetcher.pendingTracks = [track("c1", artist: "Cher", album: "Believe")]
        let s = model.queueScreen()
        #expect(titles(s) == ["Tb1", "Tc1"])
        #expect(s.sections[0].rows[0].subtitle == "Now playing · Beck")
    }
}
