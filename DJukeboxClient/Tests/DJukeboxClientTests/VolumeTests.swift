import Foundation
import Testing
@testable import DJukeboxClient

// a server that keeps only the master level
private final class MasterServer: ServerType, @unchecked Sendable {
    var master: Double? = -3
    var reachable = true
    var sent: [Double] = []

    var authHeaderValue: String { "token" }
    var url: String { "http://example.invalid" }
    var hasServer: Bool { true }

    func listTracks() async throws -> [AudioTrack] { throw ServerConnectionError.notConnected }
    func listHistory() async throws -> PlayingHistory { throw ServerConnectionError.notConnected }
    func listHistory(since: Int) async throws -> PlayingHistory { throw ServerConnectionError.notConnected }
    func post(history: ServerHistoryEntry) async throws { throw ServerConnectionError.notConnected }
    func setVolumeAdjustment(_ adjustment: VolumeAdjustment) async throws {}
    func savedGain(forHash hash: String) async throws -> Double? { nil }
    func masterGain() async throws -> Double? { master }
    func setMasterGain(_ decibels: Double) async throws {
        guard reachable else { throw ServerConnectionError.notConnected }
        sent.append(decibels)
        master = decibels
    }
    func serverVersion() async throws -> ServerVersionInfo { throw ServerConnectionError.notConnected }
}

@MainActor
struct VolumeTests {
    private func makeLocal(server: ServerType) -> (TrackFetcher, FakeAudioPlayer) {
        let fetcher = TrackFetcher(withServer: server)
        let tracks = [makeTrack("a"), makeTrack("b")]
        fetcher.trackMap = Dictionary(uniqueKeysWithValues: tracks.map { ($0.SHA1, $0) })
        let fake = FakeAudioPlayer()
        let history = HistoryFetcher(withServer: OfflineServer(), trackFetcher: fetcher)
        let player = AsyncAudioPlayer(player: fake, fetcher: fetcher, history: history)
        fetcher.add(queueType: .local, withPlayer: player)
        fetcher.audioPlayer.player = player
        return (fetcher, fake)
    }

    @Test func restoreLeavesANewTrackAlone() async {
        let (fetcher, fake) = makeLocal(server: OfflineServer())
        // the player has moved on, but the view model hasn't noticed yet
        fetcher.currentTrack = makeTrack("a")
        fake.playingTrack = makeTrack("b")

        await fetcher.restoreVolume(decibels: 6, ifStillPlaying: "a")
        fetcher.currentTrack = makeTrack("b")
        await fetcher.restoreVolume(decibels: 6, ifStillPlaying: "a")
        #expect(fake.liveGains.isEmpty)

        await fetcher.restoreVolume(decibels: 2, ifStillPlaying: "b")
        #expect(fake.liveGains == [2])
    }

    @Test func auditionRestoresOnlyWhatItChanged() {
        var audition = VolumeAudition(trackSHA1: "a", originalDecibels: 0)
        #expect(audition.restore == nil)
        #expect(audition.savedGainArrived(SavedGain(sha1: "b", decibels: 9), dragging: false) == nil)
        audition.auditioned = true
        // arrives after the drag: the slider stays put, Cancel uses the saved level
        #expect(audition.savedGainArrived(SavedGain(sha1: "a", decibels: 4), dragging: true) == nil)
        #expect(audition.restore?.sha1 == "a")
        #expect(audition.restore?.decibels == 4)
        audition.committed = true
        #expect(audition.restore == nil)
    }

    @Test func onlyTheLatestWaitingValueIsSent() async {
        var sent: [Int] = []
        let sender = LatestValueSender<Int> { value in
            await Task.yield()
            sent.append(value)
        }
        sender.submit(1)
        await Task.yield()   // let the first send start
        for value in 2...5 { sender.submit(value) }
        await sender.waitUntilIdle()

        #expect(sent.last == 5)
        #expect(sent.count <= 2)
    }

    @Test func offlineMasterChangeIsSavedAndSentOnReconnect() async {
        let server = MasterServer()
        let environment = makeEnvironment()
        defer { environment.remove() }
        let store = MasterGainStore(defaults: environment.defaults)
        let (fetcher, _) = makeLocal(server: server)
        fetcher.masterGainStore = store
        fetcher.useLocalContentOnly = true

        fetcher.previewMasterGain(decibels: -12)
        fetcher.commitMasterGain()
        #expect(store.level == -12)
        #expect(store.isPending)
        #expect(server.sent.isEmpty)

        fetcher.useLocalContentOnly = false
        fetcher.refreshMasterGain()
        await fetcher.masterGainSender.waitUntilIdle()

        #expect(server.sent == [-12])
        #expect(fetcher.masterGainDB == -12)
        #expect(!store.isPending)
    }

    @Test func failedSendStaysPendingForTheNextLaunch() async {
        let server = MasterServer()
        server.reachable = false
        let environment = makeEnvironment()
        defer { environment.remove() }
        let store = MasterGainStore(defaults: environment.defaults)
        let (fetcher, _) = makeLocal(server: server)
        fetcher.masterGainStore = store

        fetcher.previewMasterGain(decibels: -8)
        fetcher.commitMasterGain()
        await fetcher.masterGainSender.waitUntilIdle()
        #expect(store.isPending)

        let (relaunched, fake) = makeLocal(server: server)
        relaunched.masterGainStore = store
        #expect(relaunched.masterGainDB == -8)
        #expect(relaunched.isMasterGainPending)
        #expect(fake.masterGains == [-8])
    }

    @Test func masterLevelFromTheServerIsReapplied() async throws {
        let server = MasterServer()
        let environment = makeEnvironment()
        defer { environment.remove() }
        let store = MasterGainStore(defaults: environment.defaults)
        let (fetcher, fake) = makeLocal(server: server)
        fetcher.masterGainStore = store

        fetcher.refreshMasterGain()
        for _ in 0..<200 where fake.reapplies == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }

        #expect(fake.masterGains == [-3])
        #expect(fake.reapplies == 1)
        #expect(store.level == -3)
    }

    // a track enqueued before its saved gain is known is already at the master level
    @Test func newItemStartsAtTheMasterLevel() {
        let fetcher = makeFetcher(tracks: [makeTrack("a")])
        fetcher.catalog.setLocalTracks(FakeLocalTracks(["a": URL(fileURLWithPath: "/tmp/a.mp3")]))
        let player = AVDoghouseAudioPlayer(trackFinder: fetcher.catalog,
                                           historyWriter: DiscardingHistoryWriter())
        player.isPaused = true
        player.setMasterGain(decibels: -20, reapply: false)

        player.play(sha1Hash: "a")

        #expect(abs((player.currentLinearGain ?? 0) - 0.1) < 0.001)
        withExtendedLifetime(fetcher) {}
    }
}
