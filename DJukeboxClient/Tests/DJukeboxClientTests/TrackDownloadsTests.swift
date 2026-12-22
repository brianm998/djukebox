import DJukeboxCommon
import Foundation
import Testing
@testable import DJukeboxClient

// Holds each fetch until it is answered, and counts how many are held at once.
@MainActor
private final class HeldServer {
    private var held: [(url: URL, answer: CheckedContinuation<Int, Never>)] = []
    private(set) var mostAtOnce = 0
    private(set) var asked: [String] = []

    var count: Int { held.count }

    func fetch(_ request: URLRequest) async throws -> (URL, URLResponse) {
        let url = request.url!
        let status = await withCheckedContinuation { answer in
            asked.append(url.lastPathComponent)
            held.append((url, answer))
            mostAtOnce = max(mostAtOnce, held.count)
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("ID3 audio".utf8).write(to: file)
        return (file, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    func answerFirst(status: Int = 200) {
        held.removeFirst().answer.resume(returning: status)
    }

    func wait(for wanted: Int) async throws {
        while held.count < wanted { try await Task.sleep(for: .milliseconds(5)) }
    }
}

private func song(_ hash: String, artist: String = "Artist", album: String? = "Album") -> AudioTrack {
    AudioTrack(Credit: artist, Artist: artist, Album: album, Conductor: nil,
               Title: "title \(hash)", Filename: "\(hash).mp3", SHA1: hash, Duration: nil,
               AudioBitrate: nil, SampleRate: nil, TrackNumber: nil,
               Genre: nil, Year: nil, OriginalDate: nil)
}

@MainActor
private struct Fixture {
    let dir: URL
    let server = HeldServer()
    let downloads: TrackDownloads
    let fetcher: TrackFetcher
    let store: LocalTracks

    init(_ tracks: [AudioTrack]) throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("downloads-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        downloads = TrackDownloads(fetch: { [server] in try await server.fetch($0) })
        fetcher = TrackFetcher(withServer: ServerConnection(toUrl: "http://127.0.0.1:1", withToken: "tok"))
        store = LocalTracks(trackFinder: fetcher.catalog, directory: dir, scanDisk: false,
                            downloads: downloads)
        store.fetcher = fetcher
        fetcher.localTracks = store
        fetcher.cachePublishDelay = .milliseconds(1)
        fetcher.allTracks = tracks
        fetcher.trackMap = Dictionary(uniqueKeysWithValues: tracks.map { ($0.SHA1, $0) })
        fetcher.catalog.update(trackMap: fetcher.trackMap)
        fetcher.cacheDidChange()
    }

    func finishAll(of batch: Task<Void, Never>?, count: Int) async throws {
        for _ in 0..<count {
            try await server.wait(for: 1)
            server.answerFirst()
        }
        await batch?.value
        await fetcher.cachePublishTask?.value
    }

    func files() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".mp3") }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct TrackDownloadsTests {
    @Test func noMoreThanThreeDownloadsRunAtOnce() async throws {
        let tracks = (0..<8).map { song("s\($0)") }
        let fixture = try Fixture(tracks)
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        // a second batch overlapping the first shares the limit, and the files
        let first = fixture.fetcher.cache(tracks: Array(tracks.prefix(5)))
        let second = fixture.fetcher.cache(tracks: tracks)
        for _ in 0..<8 {
            try await fixture.server.wait(for: 1)
            try await Task.sleep(for: .milliseconds(10))
            #expect(fixture.server.count <= 3)
            fixture.server.answerFirst()
        }
        await first?.value
        await second?.value

        #expect(fixture.server.mostAtOnce == 3)
        #expect(fixture.server.asked.sorted() == tracks.map { $0.SHA1 })
        #expect(fixture.downloads.progress == .init(finished: 8, total: 8))
        #expect(TrackDownloads.session !== URLSession.shared)
        #expect(TrackDownloads.session.configuration.httpMaximumConnectionsPerHost == 3)
    }

    @Test func aFailedDownloadIsListedAndCanBeRetried() async throws {
        let fixture = try Fixture([song("a")])
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let batch = fixture.fetcher.cache(tracks: [song("a")])
        try await fixture.server.wait(for: 1)
        fixture.server.answerFirst(status: 500)
        await batch?.value

        #expect(fixture.downloads.failures.map { $0.id } == ["a"])
        #expect(fixture.downloads.failures.first?.reason == "HTTP 500")
        #expect(try fixture.files().isEmpty)

        let retry = fixture.fetcher.retryFailedDownloads()
        try await fixture.finishAll(of: retry, count: 1)

        #expect(fixture.downloads.failures.isEmpty)
        #expect(fixture.fetcher.cachedTrackSHA1s == ["a"])
    }

    @Test func finishedDownloadsAreCountedWithoutGoingOverTheCatalog() async throws {
        let tracks = [song("a"), song("b"), song("c", artist: "Other", album: nil)]
        let fixture = try Fixture(tracks)
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        // a scan of allTracks after this would find nothing to count
        fixture.fetcher.allTracks = []
        let albumKey = TrackFetcher.albumStatusKey(artist: "Artist", album: "Album")

        try await fixture.finishAll(of: fixture.fetcher.cache(tracks: [tracks[0]]), count: 1)
        #expect(fixture.fetcher.artistCacheStatus == ["Artist": .partial, "Other": .none])
        #expect(fixture.fetcher.albumCacheStatus[albumKey] == .partial)

        try await fixture.finishAll(of: fixture.fetcher.cache(tracks: [tracks[1]]), count: 1)
        #expect(fixture.fetcher.artistCacheStatus == ["Artist": .full, "Other": .none])
        #expect(fixture.fetcher.albumCacheStatus[albumKey] == .full)
        #expect(fixture.fetcher.cachedTrackSHA1s == ["a", "b"])
    }

    @Test func aDownloadFinishingOfflineJoinsTheOfflineCatalog() async throws {
        let fixture = try Fixture([song("a"), song("b", artist: "Other")])
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let batch = fixture.fetcher.cache(tracks: [song("a"), song("b", artist: "Other")])
        fixture.fetcher.useLocalContentOnly = true
        fixture.fetcher.showAlbums(forArtist: "Other")
        #expect(fixture.fetcher.artists.isEmpty)
        try await fixture.finishAll(of: batch, count: 2)

        #expect(fixture.fetcher.artists.map { $0.Artist } == ["Artist", "Other"])
        #expect(fixture.fetcher.albums.map { $0.SHA1 } == ["b"])
        #expect(fixture.fetcher.allTracks.map { $0.SHA1 }.sorted() == ["a", "b"])
        #expect(fixture.fetcher.artistCacheStatus == ["Artist": .full, "Other": .full])
        #expect(fixture.fetcher.catalog.audioTrack(forHash: "b") != nil)
    }

    @Test func clearingCancelsTheBatchAndDeletesTheFiles() async throws {
        let tracks = (0..<5).map { song("s\($0)") }
        let fixture = try Fixture(tracks)
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        try await fixture.finishAll(of: fixture.fetcher.cache(tracks: [tracks[0]]), count: 1)

        let batch = fixture.fetcher.cache(tracks: Array(tracks.dropFirst()))
        try await fixture.server.wait(for: 3)
        fixture.fetcher.clearCache()
        #expect(fixture.fetcher.cachedTrackSHA1s.isEmpty)
        await batch?.value
        await fixture.store.clearTask?.value
        while fixture.server.count > 0 { fixture.server.answerFirst() }
        try await Task.sleep(for: .milliseconds(50))

        #expect(try fixture.files().isEmpty)
        #expect(fixture.store.downloadedTracks.isEmpty)
        #expect(fixture.downloads.failures.isEmpty)
        #expect(!fixture.downloads.progress.isActive)

        // and downloading works again
        try await fixture.finishAll(of: fixture.fetcher.cache(tracks: [tracks[0]]), count: 1)
        #expect(try fixture.files() == ["s0.mp3"])
    }
}
