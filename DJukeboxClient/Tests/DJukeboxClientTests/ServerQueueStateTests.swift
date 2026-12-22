import Foundation
import Testing
@testable import DJukeboxClient

// Records "METHOD /path body" per host. A host starting "old" has no POST /play.
private final class QueueStub: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests: [String: [String]] = [:]

    static func recorded(_ host: String) -> [String] { lock.withLock { requests[host] ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else { return }
        let method = request.httpMethod ?? "GET"
        var line = "\(method) \(url.path)"
        // URLSession hands a protocol the body as a stream
        if let stream = request.httpBodyStream {
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            stream.open()
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer[0..<count])
            }
            stream.close()
            line += " " + String(decoding: body, as: UTF8.self)
        }
        Self.lock.withLock { Self.requests[host, default: []].append(line) }

        let status = method == "POST" && host.hasPrefix("old") ? 404 : 200
        let track = #"{"Artist":"C","Band":"A","Title":"T","Filename":"f","SHA1":"s"}"#
        let response = HTTPURLResponse(url: url, statusCode: status,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(track.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    static func player(_ host: String) -> ServerAudioPlayer {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [QueueStub.self]
        return ServerAudioPlayer(toUrl: "http://\(host)", withToken: "t",
                                 session: URLSession(configuration: configuration))
    }
}

@MainActor
struct ServerQueueStateTests {
    private let hashes = (0..<20).map { "track\($0)" }

    private func queue(paused: Bool) -> PlayingQueue {
        PlayingQueue(isPaused: paused, tracks: [makeTrack("a")],
                     playingTrackDuration: nil, playingTrackPosition: nil)
    }

    // another device paused or resumed the server: only the pushed queue says so
    @Test func pauseStateFollowsTheServersQueue() {
        let fetcher = makeFetcher()
        let player = QueueStub.player("pause.test")
        fetcher.audioPlayer.player = player

        fetcher.update(playingQueue: queue(paused: true))
        #expect(player.isPaused)
        #expect(fetcher.isPaused)

        fetcher.update(playingQueue: queue(paused: false))
        #expect(!player.isPaused)
        #expect(!fetcher.isPaused)
    }

    @Test func playAllSendsTheWholeListInOneRequest() async throws {
        let player = QueueStub.player("new.test")
        _ = try await player.playTracks(hashes.map { makeTrack($0) })

        let body = "[" + hashes.map { "\"\($0)\"" }.joined(separator: ",") + "]"
        #expect(QueueStub.recorded("new.test") == ["POST /play \(body)"])
    }

    @Test func playAllToAnOlderServerGoesOneAtATimeInOrder() async throws {
        let player = QueueStub.player("old.test")
        _ = try await player.playTracks(hashes.map { makeTrack($0) })

        #expect(Array(QueueStub.recorded("old.test").dropFirst())
                == hashes.map { "GET /play/\($0)" })
    }
}
