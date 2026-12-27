// SPDX-License-Identifier: MIT
import AVFoundation
import Foundation
import Network
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

// Moving the playing queue between the real server and the real client, both
// ways. These extend RealDataTests so they run serially with its other tests:
// they share one server. Positions are checked loosely, and the time a move
// takes is only printed (`measure ...`).

// how far a position may be from where the other player left off, in seconds
private let positionTolerance = 5.0
// how often the two players are looked at while a move is timed
private let sampleInterval = Duration.milliseconds(20)

private final class MemoryTokens: TokenStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [String: String] = [:]

    func token(account: String) -> String? { lock.withLock { tokens[account] } }
    func setToken(_ token: String, account: String) -> Bool {
        lock.withLock { tokens[account] = token }
        return true
    }
    func removeToken(account: String) { lock.withLock { tokens[account] = nil } }
}

private func seconds(_ duration: Duration) -> Double { duration / .seconds(1) }

// a position seen at some instant, as it would be `now` had it gone on playing
private struct Sample {
    var position: Double
    var at: ContinuousClock.Instant

    func playedOn(to now: ContinuousClock.Instant) -> Double { position + seconds(at.duration(to: now)) }
}

private func report(_ direction: String, gap: Double, difference: Double) {
    let kind = gap < 0 ? "overlap" : "gap"
    print(String(format: "measure %@: %@ %.2f s, position difference %+.2f s",
                 direction, kind, abs(gap), difference))
}

// The app on a phone: the real client, keeping everything in its own directory
// and found by the real ServerBrowser, with the network search stood in for.
@MainActor
private struct Phone {
    let url: String
    let environment: ClientEnvironment
    let browser: ServerBrowser
    private let preferences: String

    init(url: String, showing queue: PlayingQueueType) throws {
        self.url = url
        let root = URL(fileURLWithPath: try env("RD_CLIENT_DIR"), isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        preferences = root.appendingPathComponent("Preferences").path
        environment = ClientEnvironment(
            libraryDirectory: root.appendingPathComponent("Library", isDirectory: true),
            stateDirectory: root.appendingPathComponent("State", isDirectory: true),
            // a path as the suite name keeps the plist out of ~/Library/Preferences
            defaults: try #require(UserDefaults(suiteName: preferences)),
            session: URLSession(configuration: .ephemeral),
            downloads: TrackDownloads(),
            tokenStorage: MemoryTokens())

        let serverID = ServerID.bonjour("real-data")
        environment.pairingStore.save("local", for: serverID)
        browser = ServerBrowser(environment: environment)
        browser.locator.browse = {
            .service(name: "real-data", type: "_djukebox._tcp", domain: "local", interface: nil)
        }
        browser.locator.resolve = { _ in url }
        browser.connect(to: ServerEndpoint(url: url, token: "local", serverID: serverID),
                        showing: queue)
        _ = try player()
    }

    func fetcher() throws -> TrackFetcher { try #require(browser.currentClient).trackFetcher }

    func queue() throws -> AsyncAudioPlayer {
        try #require(try fetcher().queues[.local] as? AsyncAudioPlayer)
    }

    // the on-device player, silenced: real decoding and playback, but quietly
    func player() throws -> AVDoghouseAudioPlayer {
        let player = try #require(try queue().player as? AVDoghouseAudioPlayer)
        player.player.volume = 0
        return player
    }

    // where it is, only once it is really playing from there
    func playingPosition() throws -> Double? {
        let player = try player()
        guard player.player.timeControlStatus == .playing, player.seekTime == nil,
              let position = player.playingTrackPosition, position > 0
        else { return nil }
        return position
    }

    func close() {
        browser.currentClient?.shutdown()
        environment.defaults.removePersistentDomain(forName: preferences)
    }
}

extension RealDataTests {
    private func longHashes() throws -> [String] {
        [try env("RD_HASH_LONG_A"), try env("RD_HASH_LONG_B")]
    }

    // Keep the server's side of these tests hard to hear.
    private func turnTheServerDown() async throws {
        try await server.post("volume/master", #"{"decibels":-30}"#)
        for hash in try longHashes() {
            try await server.post("volume", #"{"scope":"track","sha1":"\#(hash)","decibels":-24}"#)
        }
    }

    private func history() async throws -> PlayingHistory {
        try await ServerConnection(toUrl: url, withToken: "local").listHistory()
    }

    private func loaded(_ phone: Phone) async throws {
        let hashes = try longHashes()
        let fetcher = try phone.fetcher()
        let found = await wait { hashes.allSatisfy { fetcher.trackMap[$0] != nil } }
        #expect(found, "the client never saw the long fixtures")
    }

    @Test func theQueueMovesToThePhoneAndBackKeepingItsSongAndPosition() async throws {
        _ = try env("RD_URL")
        let songs = try longHashes()
        try await server.drain()
        try await turnTheServerDown()
        let before = try await history()

        let phone = try Phone(url: url, showing: .remote)
        defer { phone.close() }
        try await loaded(phone)

        for hash in songs { try await server.command("play/\(hash)") }
        let midSong = try await wait {
            let queue = try await server.queue()
            return queue.hashes == songs && (queue.position ?? 0) > 6
        }
        #expect(midSong, "the server never got into the first song")

        // to the phone
        let transfer = try phone.fetcher().queueTransfer
        // this machine may have neither WiFi nor Ethernet, which would count as away
        transfer.localNetwork = { AsyncStream { $0.yield(true) } }
        let start = try await server.queue()
        var source = Sample(position: try #require(start.position), at: .now)
        var stopped: Sample?
        var started: Sample?
        transfer.moveToPhone()
        let moved = try await wait(every: sampleInterval) {
            if stopped == nil {
                let queue = try await server.queue()
                if queue.hashes.isEmpty {
                    stopped = Sample(position: source.playedOn(to: .now), at: .now)
                } else if let position = queue.position {
                    source = Sample(position: position, at: .now)
                }
            }
            if started == nil, let position = try phone.playingPosition() {
                started = Sample(position: position, at: .now)
            }
            return stopped != nil && started != nil
        }
        #expect(moved, "the queue never moved to the phone: \(transfer.state)")
        let serverStopped = try #require(stopped)
        let phoneStarted = try #require(started)
        let toPhone = phoneStarted.position - serverStopped.position
        report("to-phone", gap: seconds(serverStopped.at.duration(to: phoneStarted.at)),
               difference: toPhone)
        #expect(abs(toPhone) < positionTolerance, "the phone is \(toPhone) s from the server")
        #expect(try phone.queue().queuedHashes == songs)
        #expect(try await server.queue().hashes.isEmpty)
        #expect(transfer.state == .idle)

        // all downloaded, the phone goes offline; move only once it has settled
        let fetcher = try phone.fetcher()
        let away = try await wait {
            guard fetcher.useLocalContentOnly, let position = try phone.playingPosition()
            else { return false }
            return position > phoneStarted.position + 2
        }
        #expect(away, "the phone never played on from the downloads")
        let stateURL = try #require(phone.environment.runtimeStateURL)
        #expect(RuntimeState.saved(defaultPlayingQueue: .remote, from: stateURL).playingTrack == songs[0])

        // back to the server
        source = Sample(position: try #require(try phone.playingPosition()), at: .now)
        stopped = nil
        started = nil
        var startedAgainst = 0.0   // where the phone was when the server started
        transfer.moveToServer(using: phone.browser)
        let returned = try await wait(every: sampleInterval) {
            if started == nil {
                let queue = try await server.queue()
                if !queue.hashes.isEmpty, !queue.isPaused, let position = queue.position {
                    started = Sample(position: position, at: .now)
                    startedAgainst = stopped?.position ?? source.playedOn(to: .now)
                }
            }
            if stopped == nil {
                if try phone.queue().queuedHashes.isEmpty {
                    stopped = Sample(position: source.playedOn(to: .now), at: .now)
                } else if let position = try phone.playingPosition() {
                    source = Sample(position: position, at: .now)
                }
            }
            return stopped != nil && started != nil
        }
        #expect(returned, "the queue never moved back: \(transfer.state)")
        let phoneStopped = try #require(stopped)
        let serverStarted = try #require(started)
        let toServer = serverStarted.position - startedAgainst
        report("to-server", gap: seconds(phoneStopped.at.duration(to: serverStarted.at)),
               difference: toServer)
        #expect(abs(toServer) < positionTolerance, "the server is \(toServer) s from the phone")
        #expect(try await server.queue().hashes == songs)
        #expect(try phone.queue().queuedHashes.isEmpty)
        #expect(await wait { transfer.state == .idle }, "the move did not finish: \(transfer.state)")

        // a relaunch doesn't bring the queue back to the phone
        phone.browser.currentClient?.shutdown()
        let relaunched = Client(serverURL: url, token: "local", environment: phone.environment)
        defer { relaunched.shutdown() }
        let restored = await wait {
            relaunched.trackFetcher.loadState == .loaded && !relaunched.trackFetcher.isAwaitingSavedState
        }
        #expect(restored, "the relaunched client never finished loading")
        let local = try #require(relaunched.trackFetcher.queues[.local] as? AsyncAudioPlayer)
        #expect(local.queuedHashes.isEmpty, "the moved queue came back: \(local.queuedHashes)")

        // the moved song finishes on the server: one play, and the moves no skip
        let finished = try await wait {
            let queue = try await server.queue()
            let plays = try await history().plays[songs[0]]?.count ?? 0
            return queue.hashes == [songs[1]] && plays > (before.plays[songs[0]]?.count ?? 0)
        }
        #expect(finished, "the first song never finished on the server")
        // anything else that was going to be recorded has time to arrive
        try await Task.sleep(for: .seconds(1))
        let after = try await history()
        #expect(after.skips == before.skips, "a move recorded a skip")
        #expect(after.plays[songs[0]]?.count == (before.plays[songs[0]]?.count ?? 0) + 1)
        #expect(after.plays[songs[1]] == before.plays[songs[1]])
        try await server.drain()
    }

    @Test func movingOntoAServerQueueWaitsToBeConfirmedAndThenReplacesIt() async throws {
        _ = try env("RD_URL")
        let songs = try longHashes()
        try await server.drain()
        try await turnTheServerDown()

        let phone = try Phone(url: url, showing: .local)
        defer { phone.close() }
        phone.browser.locator.browse = {
            Issue.record("searched the network although the server is known")
            throw CancellationError()
        }
        try await loaded(phone)

        for hash in [hashC, hashA] { try await server.command("play/\(hash)") }
        try await server.command("pause")
        let theirs = try await wait {
            let queue = try await server.queue()
            return queue.isPaused && queue.hashes == [hashC, hashA]
        }
        #expect(theirs, "the server's queue is not C, A, paused")

        let fetcher = try phone.fetcher()
        let tracks = try songs.map { try #require(fetcher.trackMap[$0]) }
        #expect(await fetcher.playAll(tracks))
        let midSong = try await wait { (try phone.playingPosition() ?? 0) > 3 }
        #expect(midSong, "the phone never got into the first song")
        let before = try await history()

        let transfer = fetcher.queueTransfer
        transfer.moveToServer(using: phone.browser)
        let asked = await wait {
            if case .needsConfirmation = transfer.state { return true }
            return false
        }
        #expect(asked, "nothing asked before replacing the server's queue: \(transfer.state)")
        if case .needsConfirmation(let theirTop, let ourTop) = transfer.state {
            #expect(theirTop?.SHA1 == hashC)
            #expect(ourTop?.SHA1 == songs[0])
        }
        #expect(try await server.queue().hashes == [hashC, hashA])
        #expect(try phone.queue().queuedHashes == songs)

        let position = try #require(try phone.playingPosition())
        let confirmed = ContinuousClock.now
        transfer.confirm()
        let replaced = try await wait {
            let queue = try await server.queue()
            return queue.hashes == songs && !queue.isPaused && transfer.state == .idle
        }
        #expect(replaced, "the server's queue was not replaced: \(transfer.state)")
        let now = try #require(try await server.queue().position)
        let expected = Sample(position: position, at: confirmed).playedOn(to: .now)
        #expect(abs(now - expected) < positionTolerance, "the server is at \(now), not \(expected)")
        #expect(try phone.queue().queuedHashes.isEmpty)

        // the replaced queue was neither played nor skipped
        try await Task.sleep(for: .seconds(1))
        let after = try await history()
        #expect(after.plays == before.plays)
        #expect(after.skips == before.skips)
        try await server.drain()
    }
}
