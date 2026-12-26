import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

// Holds every download until open() is called, then answers with a small mp3
// (or 401 if the request lacks the client's token).
private final class GatedServer: Sendable {
    private let gate: AsyncStream<Void>
    private let opener: AsyncStream<Void>.Continuation

    init() { (gate, opener) = AsyncStream.makeStream(of: Void.self) }

    func open() { opener.finish() }

    func fetch(_ request: URLRequest) async throws -> (URL, URLResponse) {
        for await _ in gate {}
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("ID3 audio".utf8).write(to: file)
        let status = request.value(forHTTPHeaderField: "Authorization") == "tok" ? 200 : 401
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: nil, headerFields: nil)!
        return (file, response)
    }
}

private struct Sandbox {
    let dir: URL
    let server = GatedServer()
    let downloads: TrackDownloads
    let tracks = [makeTrack("a"), makeTrack("b")]

    var databaseURL: URL { dir.appendingPathComponent(LocalCache.databaseName) }

    init() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("retire-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        downloads = TrackDownloads(fetch: { [server] in try await server.fetch($0) })
    }

    // A client of a server that refuses connections, with its catalog filled in.
    @MainActor
    func makeClient(token: String = "tok") -> Client {
        let client = Client(serverURL: "http://127.0.0.1:1", token: token,
                            initialQueueType: .local,
                            restoring: RuntimeState(isPaused: true, isOffline: false,
                                                    playingQueue: .local),
                            environment: makeEnvironment(), onUnauthorized: nil,
                            makeLocalTracks: {
            LocalTracks(trackFinder: $0, directory: dir, scanDisk: false,
                        downloads: downloads)
        })
        let fetcher = client.trackFetcher
        fetcher.persistsOnQueueChange = false
        fetcher.allTracks = tracks
        fetcher.catalog.update(trackMap: Dictionary(uniqueKeysWithValues: tracks.map { ($0.SHA1, $0) }))
        return client
    }
}

// The parts of a client that must not outlive it.
@MainActor
private struct Retired {
    weak var fetcher: TrackFetcher?
    weak var catalog: TrackCatalog?
    weak var localTracks: LocalTracks?
    weak var database: LocalDatabase?

    init(_ client: Client) throws {
        let store = try #require(client.trackFetcher.localTracks as? LocalTracks)
        fetcher = client.trackFetcher
        catalog = client.trackFetcher.catalog
        localTracks = store
        // through a non-optional: assigned directly, #require would expect an optional
        let pending = try #require(store.pendingHistoryStore)
        database = pending
    }

    var isFreed: Bool {
        fetcher == nil && catalog == nil && localTracks == nil && database == nil
    }

    // requests already in flight may hold on for a moment
    func waitUntilFreed() async throws {
        let deadline = Date(timeIntervalSinceNow: 10)
        while !isFreed && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

@MainActor
struct ClientRetirementTests {
    // Makes a client, starts caching on it, and retires it mid-download.
    private func retireWhileCaching(_ sandbox: Sandbox) throws -> (Retired, Task<Void, Never>) {
        let client = sandbox.makeClient()
        let batch = try #require(client.trackFetcher.cache(tracks: sandbox.tracks))
        let retired = try Retired(client)
        client.shutdown()
        return (retired, batch)
    }

    @Test(.timeLimit(.minutes(1)))
    func shutdownFreesTheCatalogAndDatabaseDuringADownload() async throws {
        let sandbox = try Sandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.dir) }

        let (retired, batch) = try retireWhileCaching(sandbox)
        try await retired.waitUntilFreed()

        #expect(retired.fetcher == nil)
        #expect(retired.catalog == nil)
        #expect(retired.localTracks == nil)
        #expect(retired.database == nil)
        sandbox.server.open()
        await batch.value
    }

    @Test(.timeLimit(.minutes(1)))
    func tracksDownloadedAcrossAReconnectShowAsDownloaded() async throws {
        let sandbox = try Sandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.dir) }

        let (retired, batch) = try retireWhileCaching(sandbox)
        try await retired.waitUntilFreed()
        let client = sandbox.makeClient()
        defer { client.shutdown() }
        sandbox.server.open()
        await batch.value
        await client.trackFetcher.cachePublishTask?.value

        #expect(client.trackFetcher.downloadedTracks.map { $0.SHA1 }.sorted() == ["a", "b"])
        #expect(client.trackFetcher.cachedTrackSHA1s == ["a", "b"])
    }

    @Test(.timeLimit(.minutes(1)))
    func aDownloadFinishingWithNoClientIsStillRecorded() async throws {
        let sandbox = try Sandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.dir) }

        let (retired, batch) = try retireWhileCaching(sandbox)
        try await retired.waitUntilFreed()
        sandbox.server.open()
        await batch.value

        let database = try #require(LocalDatabase(path: sandbox.databaseURL.path))
        #expect(database.allTracks().map { $0.SHA1 }.sorted() == ["a", "b"])
    }

    @Test(.timeLimit(.minutes(1)))
    func failedDownloadsReachTheErrorBanner() async throws {
        let sandbox = try Sandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.dir) }
        // the server answers 401 to this token
        let client = sandbox.makeClient(token: "bad")
        defer { client.shutdown() }

        let batch = try #require(client.trackFetcher.cache(tracks: sandbox.tracks))
        sandbox.server.open()
        await batch.value

        #expect(client.trackFetcher.userError?.message == "Couldn't download 2 of 2 tracks.")
    }

    @Test(.timeLimit(.minutes(1)))
    func clearingTheCacheMidDownloadIsNotAFailure() async throws {
        let sandbox = try Sandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.dir) }
        let client = sandbox.makeClient()
        defer { client.shutdown() }

        let batch = try #require(client.trackFetcher.cache(tracks: sandbox.tracks))
        // let the batch reach the queue, so that there is something to drop
        let deadline = Date(timeIntervalSinceNow: 10)
        while !client.trackFetcher.downloads.progress.isActive && Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        client.trackFetcher.clearCache()
        sandbox.server.open()
        await batch.value

        #expect(client.trackFetcher.userError == nil)
    }
}
