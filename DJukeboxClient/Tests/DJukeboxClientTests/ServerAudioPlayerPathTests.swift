import Foundation
import Testing
@testable import DJukeboxClient

/// Answers every request to its own made-up host with a 404 and records the URL.
private final class RecordingProtocol: URLProtocol, @unchecked Sendable {
    static let host = "random-paths.djukebox.invalid"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var urls: [String] = []

    static var recorded: [String] { lock.withLock { urls } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 404,
                                             httpVersion: nil, headerFields: nil)
        else { return }
        Self.lock.withLock { Self.urls.append(url.absoluteString) }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
struct ServerAudioPlayerPathTests {
    // the escaped paths here are the ones the server's route tests send
    @Test func artistNamesAreSentAsOnePathComponent() async {
        URLProtocol.registerClass(RecordingProtocol.self)
        defer { URLProtocol.unregisterClass(RecordingProtocol.self) }
        let base = "http://\(RecordingProtocol.host)"
        let player = ServerAudioPlayer(toUrl: base, withToken: "t")

        // the empty 404 fails to decode; only the request matters here
        _ = try? await player.playRandomTrack(forArtist: "AC/DC")
        _ = try? await player.playNewRandomTrack(forArtist: "Who? #1")

        #expect(RecordingProtocol.recorded == ["\(base)/rand/AC%2FDC",
                                               "\(base)/newrand/Who%3F%20%231"])
    }
}
