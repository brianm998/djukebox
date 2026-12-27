import Foundation
import os
import Testing
import DJukeboxLiveActivityShared
@testable import DJukeboxClient

// A server's queue with Play Forever, one per host: skipping the last track with
// it on starts another, as the real one does.
private final class QueueServerStub: URLProtocol {
    struct Server {
        var tracks: [String] = []
        var isPaused = false
        var playForever = false
        var refusesSwitch = false
        var refusesFill = false
        var commands: [String] = []   // everything but the queue reads
    }

    static let servers = OSAllocatedUnfairLock(initialState: [String: Server]())

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let sent = request.httpBodyStream.map(Self.read) ?? Data()
        let (status, body) = Self.servers.withLock { servers -> (Int, Data) in
            var server = servers[host] ?? Server()
            defer { servers[host] = server }
            let path = url.pathComponents.dropFirst()
            if path.first != "queue" { server.commands.append(path.joined(separator: "/")) }
            switch path.first {
            case "queue":
                return (200, Self.queueJSON(server))
            case "playforever":
                if server.refusesSwitch { return (500, Data()) }
                let values = try? JSONDecoder().decode([String: Bool].self, from: sent)
                guard let enabled = values?["enabled"] else { return (400, Data()) }
                server.playForever = enabled
            case "playuntil":
                if server.refusesFill { return (500, Data()) }
                return (200, Self.queueJSON(server))
            case "stop" where path.count == 1:
                server.tracks = Array(server.tracks.prefix(1))
            case "stop":
                server.tracks = Array(server.tracks.dropFirst())
                if server.tracks.isEmpty && server.playForever {
                    server.tracks = ["picked"]
                    server.isPaused = false
                }
            case "pause":
                server.isPaused = true
            default:
                break
            }
            return (200, Data())
        }
        let response = HTTPURLResponse(url: url, statusCode: status,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            data.append(buffer, count: count)
        }
        return data
    }

    private static func queueJSON(_ server: Server) -> Data {
        let tracks = (try? JSONEncoder().encode(server.tracks.map { makeTrack($0) })) ?? Data()
        return Data("""
            {"isPaused": \(server.isPaused), "playForever": \(server.playForever),
             "tracks": \(String(decoding: tracks, as: UTF8.self))}
            """.utf8)
    }
}

@MainActor
private final class StayingBrowser: LiveActivityBrowsing {
    var playbackMode: PlaybackMode { .local }
    func switchToLocal() {}
    func switchToServer() async -> PlaybackMode { .local }
}

@MainActor
struct PlayForeverSwitchTests {
    // Gives `fetcher` a server queue at a stub of its own, and returns its host.
    private func addServer(to fetcher: TrackFetcher,
                           _ server: QueueServerStub.Server = .init()) -> String
    {
        let host = "\(UUID().uuidString.lowercased()).test"
        QueueServerStub.servers.withLock { $0[host] = server }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QueueServerStub.self]
        fetcher.add(queueType: .remote,
                    withPlayer: ServerAudioPlayer(toUrl: "http://\(host)", withToken: "t",
                                                  session: URLSession(configuration: configuration)))
        return host
    }

    private func server(_ host: String) -> QueueServerStub.Server {
        QueueServerStub.servers.withLock { $0[host] ?? .init() }
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<250 where !condition() {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func actions(for fetcher: TrackFetcher) -> LiveActivityActions {
        LiveActivityActions(browser: StayingBrowser(), fetcherProvider: { fetcher })
    }

    private func frame(_ fields: String) throws -> StreamFrame {
        let json = #"{"type":"queue","queue":{"isPaused":false,"tracks":[]\#(fields)}}"#
        return try JSONDecoder().decode(StreamFrame.self, from: Data(json.utf8))
    }

    @Test func aQueueWithoutTheFieldDecodesAsUnsupported() throws {
        #expect(try #require(try frame("").queue).playForever == nil)
        #expect(try #require(try frame(#","playForever":true"#).queue).playForever == true)
    }

    @Test func theSwitchGoesToTheViewedQueueOnly() async throws {
        let rig = try PlayForeverLocalTests().makeRig(downloaded: ["a"])
        defer { rig.tearDown() }
        let host = addServer(to: rig.fetcher)

        try rig.fetcher.watch(queue: .local)
        #expect(await rig.fetcher.setPlayForever(true))
        await waitFor { rig.fetcher.playForever == true }
        #expect(rig.fetcher.playForever == true)
        #expect(rig.queue.playForever)
        #expect(server(host).commands.isEmpty)

        try rig.fetcher.watch(queue: .remote)
        #expect(await rig.fetcher.setPlayForever(true))
        #expect(await rig.fetcher.setPlayForever(false))
        #expect(server(host).commands == ["playforever", "playforever"])
        #expect(!server(host).playForever)
        #expect(rig.queue.playForever)
        #expect(rig.fetcher.userError == nil)

        QueueServerStub.servers.withLock { $0[host]?.refusesSwitch = true }
        #expect(await !rig.fetcher.setPlayForever(true))
        #expect(rig.fetcher.userError?.message.hasPrefix("Couldn't switch Play Forever on") == true)
        #expect(rig.queue.playForever)
    }

    @Test func pushedFramesAndSwitchingQueuesUpdateTheValue() async throws {
        let rig = try PlayForeverLocalTests().makeRig(downloaded: ["a"])
        defer { rig.tearDown() }
        rig.queue.playForever = true
        _ = addServer(to: rig.fetcher)

        try rig.fetcher.watch(queue: .local)
        await waitFor { rig.fetcher.playForever == true }
        #expect(rig.fetcher.playForever == true)

        try rig.fetcher.watch(queue: .remote)
        #expect(rig.fetcher.playForever != true)   // not the local queue's
        await waitFor { rig.fetcher.playForever == false }
        #expect(rig.fetcher.playForever == false)

        Client.route(try frame(#","playForever":true"#), monitor: nil,
                     fetcher: rig.fetcher, history: nil, historyWriter: nil)
        #expect(rig.fetcher.playForever == true)
        #expect(TrackFetcher(browsing: rig.fetcher).playForever == true)
        Client.route(try frame(""), monitor: nil,
                     fetcher: rig.fetcher, history: nil, historyWriter: nil)
        #expect(rig.fetcher.playForever == nil)

        try rig.fetcher.watch(queue: .local)
        await waitFor { rig.fetcher.playForever == true }
        #expect(rig.fetcher.playForever == true)
    }

    @Test func lockScreenStopOnTheDeviceQueueEndsSilentAndOff() async throws {
        let rig = try PlayForeverLocalTests().makeRig(downloaded: ["a", "b"])
        defer { rig.tearDown() }
        rig.player.play(sha1Hash: "a")
        rig.queue.playForever = true
        try rig.fetcher.watch(queue: .local)

        await actions(for: rig.fetcher).stop()

        #expect(rig.player.hasNothingLoaded)
        #expect(rig.player.trackQueue.isEmpty)
        #expect(!rig.queue.playForever)
        #expect(rig.fetcher.playForever == false)
    }

    @Test func lockScreenStopOnTheServerQueueEndsSilentAndOff() async throws {
        let fetcher = makeFetcher()
        let host = addServer(to: fetcher, .init(tracks: ["a", "b"], playForever: true))
        try fetcher.watch(queue: .remote)

        await actions(for: fetcher).stop()

        #expect(server(host).tracks.isEmpty)
        #expect(!server(host).playForever)
        #expect(server(host).commands == ["playforever", "stop", "stop/a/-1"])
        #expect(fetcher.playForever == false)
        #expect(fetcher.userError == nil)
    }

    @Test func lockScreenStopPausesAndReportsWhenTheSwitchFails() async throws {
        let fetcher = makeFetcher()
        let host = addServer(to: fetcher, .init(tracks: ["a"], playForever: true,
                                                refusesSwitch: true))
        try fetcher.watch(queue: .remote)

        await actions(for: fetcher).stop()

        #expect(server(host).isPaused)   // the pick it started is silent
        #expect(server(host).commands.last == "pause")
        #expect(fetcher.userError?.message.hasPrefix("Couldn't switch off Play Forever") == true)
    }

    @Test func afterClearQueueOnePressOfPlayStartsASong() async throws {
        let rig = try PlayForeverLocalTests().makeRig(downloaded: ["a"])
        defer { rig.tearDown() }
        rig.player.play(sha1Hash: "a")
        rig.queue.playForever = true
        try rig.fetcher.watch(queue: .local)
        await rig.fetcher.perform("clear") { _ = try await $0.clearPlayingQueue() }
        await waitFor { rig.fetcher.currentTrack == nil && rig.fetcher.playForever == true }
        #expect(!rig.fetcher.isPaused)
        #expect(rig.fetcher.showsPlayButton)

        await rig.fetcher.perform("play") { _ = try await $0.resumePlaying() }

        await waitFor { rig.fetcher.currentTrack?.SHA1 == "a" }
        #expect(rig.player.playingTrack?.SHA1 == "a")
        #expect(!rig.fetcher.showsPlayButton)
    }

    @Test func playUntilSwitchesTheViewedQueueOffBeforeFillingIt() async throws {
        let rig = try PlayForeverLocalTests().makeRig(downloaded: ["a"])
        defer { rig.tearDown() }
        let host = addServer(to: rig.fetcher, .init(playForever: true))
        rig.queue.playForever = true
        try rig.fetcher.watch(queue: .local)
        await waitFor { rig.fetcher.playForever == true }

        rig.fetcher.playUntil(date: Date().addingTimeInterval(3600))

        await waitFor { !rig.queue.playForever && rig.fetcher.playForever == false }
        #expect(!rig.queue.playForever)
        #expect(rig.playing == "a")
        #expect(server(host).playForever)
        #expect(server(host).commands.isEmpty)

        rig.queue.playForever = true
        try rig.fetcher.watch(queue: .remote)
        await waitFor { rig.fetcher.playForever == true }

        rig.fetcher.playUntil(date: Date().addingTimeInterval(3600))

        await waitFor { server(host).commands.count == 2 }
        #expect(server(host).commands.first == "playforever")
        #expect(server(host).commands.last?.hasPrefix("playuntil/") == true)
        #expect(!server(host).playForever)
        #expect(rig.queue.playForever)
        #expect(rig.fetcher.userError == nil)
    }

    @Test(arguments: [(false, 3600.0), (true, -60.0)])
    func playUntilSendsNoSwitchWhenOffOrPast(isOn: Bool, offset: TimeInterval) async throws {
        let fetcher = makeFetcher()
        let host = addServer(to: fetcher, .init(playForever: isOn))
        try fetcher.watch(queue: .remote)
        await waitFor { fetcher.playForever == isOn }

        fetcher.playUntil(date: Date().addingTimeInterval(offset))

        await waitFor { !server(host).commands.isEmpty }
        #expect(server(host).commands.count == 1)
        #expect(server(host).commands.first?.hasPrefix("playuntil/") == true)
        #expect(server(host).playForever == isOn)
    }

    @Test func playUntilDoesNotFillWhenTheSwitchFails() async throws {
        let fetcher = makeFetcher()
        let host = addServer(to: fetcher, .init(playForever: true, refusesSwitch: true))
        try fetcher.watch(queue: .remote)
        await waitFor { fetcher.playForever == true }

        fetcher.playUntil(date: Date().addingTimeInterval(3600))

        await waitFor { fetcher.userError != nil }
        #expect(fetcher.userError?.message.hasPrefix("Couldn't switch Play Forever off") == true)
        // the fill would follow at once
        try await Task.sleep(for: .milliseconds(200))
        #expect(server(host).commands == ["playforever"])
    }

    @Test func playUntilLeavesItOffWhenTheFillFails() async throws {
        let fetcher = makeFetcher()
        let host = addServer(to: fetcher, .init(playForever: true, refusesFill: true))
        try fetcher.watch(queue: .remote)
        await waitFor { fetcher.playForever == true }

        fetcher.playUntil(date: Date().addingTimeInterval(3600))

        await waitFor { fetcher.userError != nil }
        #expect(fetcher.userError?.message.hasPrefix("Couldn't fill the queue") == true)
        #expect(!server(host).playForever)
        #expect(server(host).commands.count == 2)
    }

    @Test func lockScreenPlayWithAnEmptyDeviceQueueLeavesItOn() async throws {
        let rig = try PlayForeverLocalTests().makeRig(downloaded: ["a"])
        defer { rig.tearDown() }
        rig.queue.playForever = true
        try rig.fetcher.watch(queue: .local)
        await rig.fetcher.perform("clear") { _ = try await $0.clearPlayingQueue() }
        await waitFor { rig.fetcher.currentTrack == nil && rig.fetcher.playForever == true }

        await actions(for: rig.fetcher).playPause()

        #expect(rig.playing == "a")
        #expect(rig.queue.playForever)
    }

    @Test func lockScreenPlayWithAnEmptyServerQueueLeavesItOn() async throws {
        let fetcher = makeFetcher()
        let host = addServer(to: fetcher, .init(playForever: true))
        try fetcher.watch(queue: .remote)
        await waitFor { fetcher.playForever == true }

        await actions(for: fetcher).playPause()

        #expect(server(host).commands.count == 1)
        #expect(server(host).commands.first?.hasPrefix("playuntil/") == true)
        #expect(server(host).playForever)
    }
}
