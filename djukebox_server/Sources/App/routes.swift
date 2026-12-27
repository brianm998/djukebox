import Vapor
import NIOCore
import DJukeboxCommon
import Foundation

// How often /stream pings its client; one that hasn't answered by the next ping
// is closed, so a dead or suspended peer lasts at most twice this.
// nonisolated(unsafe) var: only so tests can shorten it.
nonisolated(unsafe) var streamPingInterval: TimeAmount = .seconds(30)

// F32: many route handlers call straight into JukeboxDatabase (synchronous
// SQLite via a private serial DispatchQueue, see JukeboxDatabase.swift) or do
// FileManager enumeration (e.g. /discover's directory ingest). Left inline,
// that work blocks the calling NIO event-loop thread for its duration. This
// helper runs the blocking work on a background queue and bridges the result
// back with a checked continuation, so the `async` handler actually suspends
// while it runs instead of just being marked `async` for show. It deliberately
// does NOT change JukeboxDatabase itself (that's the actor-conversion, the
// "real" fix, and is out of scope here — see the F32 commit message).
func offload<T>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                continuation.resume(returning: try work())
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }
}

// What GET /version announces.
public struct VersionInfo: Content {
    public let name: String
    public let version: String
    // from build-info.json; left out of the JSON when unknown
    public let build: String?
    public let commit: String?
    public let date: String?
}

// read once, at first use (startup); nil when there is no readable file
let serverBuildInfo: DJukeboxBuildInfo? = Bundle.main.executableURL.flatMap {
    DJukeboxBuildInfo.load(from: $0.resolvingSymlinksInPath().deletingLastPathComponent()
                             .appendingPathComponent(DJukeboxBuildInfo.fileName))
}

public struct HistoryEntry: Content {
    public let hash: String
    public let time: Int
    public let fullyPlayed: Bool
}

public struct AudioTrack: Content, AudioTrackType {
    public let Credit: String
    public let Artist: String
    public let Album: String?
    public let Conductor: String?
    public let Title: String
    public let Filename: String
    public let SHA1: String
    public let Duration: String?
    public let AudioBitrate: String?
    public let SampleRate: String?
    public let TrackNumber: String?
    public let Genre: String?
    public let Year: String?
    public let OriginalDate: String?

    // Wire-compatible with the .json sidecar files (every existing one on
    // disk): those keys predate the Credit/Artist rename, so they're pinned
    // here rather than renamed.
    private enum CodingKeys: String, CodingKey {
        case Credit = "Artist"
        case Artist = "Band"
        case Album, Conductor, Title, Filename, SHA1, Duration
        case AudioBitrate, SampleRate, TrackNumber, Genre, Year, OriginalDate
    }

    public var timeInterval: Double? {
        // expecting 0:07:11 (approx); anything else is unknown (nil)
        guard let clock = self.Duration?.split(separator: " ").first else { return nil }
        let parts = clock.split(separator: ":")
        let values = parts.compactMap { Double($0) }.filter { $0.isFinite && $0 >= 0 }
        guard parts.count == 3, values.count == 3 else { return nil }
        let total = values[0] * 60 * 60 + values[1] * 60 + values[2]
        return total.isFinite ? total : nil
    }

    private func sanitizeDuration() -> String? {
        // "0:07:11 (approx)" or plain "0:07:11"
        guard let duration = self.Duration else { return nil }
        let clock = duration.prefix { $0 != "(" }
          .trimmingCharacters(in: .whitespacesAndNewlines)
        return clock.isEmpty ? nil : clock
    }
    
    public var sanitized: AudioTrack {
        return AudioTrack(
          Credit: self.Credit,
          Artist: self.Artist,
          Album: self.Album,
          Conductor: self.Conductor,
          Title: self.Title,
          Filename: self.Filename,
          SHA1: self.SHA1,
          Duration: self.sanitizeDuration(),
          AudioBitrate: self.AudioBitrate,
          SampleRate: self.SampleRate,
          TrackNumber: self.TrackNumber,
          Genre: self.Genre,
          Year: self.Year,
          OriginalDate: self.OriginalDate
        )
    }
}

extension AudioTrack {
    // in an extension, so the memberwise initialiser is kept
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func optional(_ key: CodingKeys) throws -> String? {
            try values.decodeIfPresent(String.self, forKey: key)
        }
        let filename = try values.decode(String.self, forKey: .Filename)
        self.init(
          Credit: try values.decode(String.self, forKey: .Credit),
          Artist: try values.decode(String.self, forKey: .Artist),
          Album: try optional(.Album),
          Conductor: try optional(.Conductor),
          // a sidecar with no Title is listed under its file name
          Title: try optional(.Title) ?? filename,
          Filename: filename,
          SHA1: try values.decode(String.self, forKey: .SHA1),
          Duration: try optional(.Duration),
          AudioBitrate: try optional(.AudioBitrate),
          SampleRate: try optional(.SampleRate),
          TrackNumber: try optional(.TrackNumber),
          Genre: try optional(.Genre),
          Year: try optional(.Year),
          OriginalDate: try optional(.OriginalDate))
    }
}

extension IngestReport: Content {}

public struct PlayingQueue: Content {
    let isPaused: Bool
    let tracks: [AudioTrack]
    let playingTrackDuration: TimeInterval?
    let playingTrackPosition: TimeInterval?
    let playForever: Bool
}

// The body of POST /playforever.
public struct PlayForever: Content {
    public let enabled: Bool
}

public struct PlayingHistory: Content {
    let plays: [String: [Double]]
    let skips: [String: [Double]]
}

// A persisted playback gain (in decibels) scoped to a single track, a whole
// album, or a whole artist. Used both as the POST body when a client sets/clears
// an adjustment and as the elements of the GET /volume listing. Only the fields
// relevant to `scope` need be set: track -> sha1, album -> artist + album,
// artist -> artist.
public struct VolumeAdjustment: Content {
    public let scope: String        // "track" | "album" | "artist"
    public let sha1: String?
    public let artist: String?
    public let album: String?
    public let decibels: Double
}

// The single global master gain (dB). A reduction from full volume (<= 0 dB;
// 0 = full), applied on top of every per-track/album/artist gain. Used as the
// GET /volume/master response and the POST /volume/master body.
public struct MasterVolume: Content {
    public let decibels: Double
}

// AudioLevels is the shared (DJukeboxCommon) wire type for the VU-meter levels;
// teach it to serialize as a Vapor response. It is already Codable, so Content's
// defaults do the rest.
extension AudioLevels: @retroactive Content {}

// A lightweight playback-position update, pushed a couple of times a second while
// playing so the client's progress bar advances between (rarer) full queue frames.
public struct PlaybackPosition: Content {
    public let position: TimeInterval?
    public let duration: TimeInterval?
}

// One frame on the /stream WebSocket. Exactly one payload field is set, picked by
// `type`, so the client can push levels, queue changes, position ticks, and
// history changes over a single connection instead of polling those endpoints.
public struct StreamFrame: Content {
    public let type: String   // "levels" | "queue" | "position" | "history"
    public var levels: AudioLevels? = nil
    public var queue: PlayingQueue? = nil
    public var position: PlaybackPosition? = nil
    public var history: PlayingHistory? = nil

    static func levels(_ l: AudioLevels) -> StreamFrame { StreamFrame(type: "levels", levels: l) }
    static func queue(_ q: PlayingQueue) -> StreamFrame { StreamFrame(type: "queue", queue: q) }
    static func position(_ p: PlaybackPosition) -> StreamFrame { StreamFrame(type: "position", position: p) }
    static func history(_ h: PlayingHistory) -> StreamFrame { StreamFrame(type: "history", history: h) }
}

// Registers the routes that require auth (loopback or a paired token) onto
// `protected` (an `app.grouped(AuthMiddleware(...))`), except for
// the legacy `/stream/:auth/:sha1`, whose token travels as the `:auth` path parameter
// rather than the `Authorization` header. AuthMiddleware checks both, so that
// route is ALSO registered on `protected` — it just presents its credential
// differently. See AuthController.swift for the middleware itself.
func trackServingRoutes(_ protected: any RoutesBuilder) throws {

    // Json list of all known tracks. Encoded once per catalog change and served
    // with an ETag; a matching If-None-Match gets 304 and no body.
    // curl -H Authorization:<token> localhost:8080/tracks
    protected.get("tracks") { req async throws -> Response in
        let catalog = try await catalogCache.current()
        var headers = HTTPHeaders()
        headers.replaceOrAdd(name: .eTag, value: catalog.etag)
        // clients may keep the body but must ask again before using it
        headers.replaceOrAdd(name: .cacheControl, value: "no-cache")
        if catalog.matches(ifNoneMatch: req.headers[.ifNoneMatch]) {
            return Response(status: .notModified, headers: headers)
        }
        headers.contentType = .json
        return Response(status: .ok, headers: headers, body: .init(data: catalog.body))
    }

    // stream a track by hash
    // curl -H Authorization:<token> localhost:8080/audio/8ba165d9fe8f1050687dfa0f34ab42df6a29e72c
    @Sendable func streamTrack(_ req: Request) async throws -> Response {
        let authControl = AuthController(pairing: pairingService, trackFinder: trackFinder)
        return try await authControl.trackFromPath(from: req) { _, filepath in
            return try await req.fileio.asyncStreamFile(at: filepath)
        }
    }
    protected.get("audio", ":sha1", use: streamTrack)

    // The old form, with the token in the URL. Kept for one release so that
    // clients not yet updated can still play; remove after that.
    protected.get("stream", ":auth", ":sha1", use: streamTrack)

    // Json info about a track by hash
    // curl -H Authorization:<token> localhost:8080/info/8ba165d9fe8f1050687dfa0f34ab42df6a29e72c
    protected.get("info", ":sha1") { req -> AudioTrack in
        let authControl = AuthController(pairing: pairingService, trackFinder: trackFinder)
        return try authControl.track(from: req) { track, _ in
            return track
        }
    }

    // curl -H 'Authorization: <token>' -H 'Path: /qp/mp3/new-album' http://127.0.0.1:8080/discover
    // F32: the worst offender — a full recursive directory walk (FileManager
    // enumerator), a JSON decode of every sidecar, and a DB transaction. Auth is
    // gated by AuthMiddleware ahead of this handler; the actual ingest is
    // offloaded so the event-loop thread is free while it runs.
    protected.get("discover") { req async throws -> Response in
        guard let path = req.headers.first(name: "Path") else { throw Abort(.badRequest) }

        Log.d("finding at path \(path)")
        let report: IngestReport
        do {
            report = try await offload {
                try jukeboxDatabase.ingest(directory: path, musicDir: musicDir,
                                           into: trackFinder)
            }
        } catch JukeboxDatabaseError.notADirectory {
            throw Abort(.notFound, reason: "not a readable directory")
        } catch JukeboxDatabaseError.outsideMusicDirectory {
            throw Abort(.forbidden, reason: "not in the music directory")
        }
        // nothing but failures is a failed ingest
        let failed = report.ingested == 0 && !report.failures.isEmpty
        let response = Response(status: failed ? .unprocessableEntity : .ok)
        try response.content.encode(report)
        return response
    }
}

func historyRoutes(_ protected: any RoutesBuilder) throws {
    // json content of played tracks
    // The whole history is large, so it is copied, filtered and encoded off the
    // event loop.
    protected.get("history") { req async throws -> Response in
        try await historyResponse { history.all }
    }

    // json content of played tracks
    protected.get("history",  ":since") { req async throws -> Response in
        if let sinceString = req.parameters.get("since"),
           let since = Double(sinceString)
        {
            let date = Date(timeIntervalSince1970: since)
            return try await historyResponse { history.since(time: date) }
        }
        throw Abort(.notFound)
    }

    // curl -H 'Authorization: foo' -H 'content-type: application/json' -d '{"hash":"foo","time":41220,"fullyPlayed":true}' http://127.0.0.1:8080/history
    // this writes to a history entry
    // F32: historyWriter.writePlay/writeSkip write through to JukeboxDatabase
    // (real, synchronous SQLite I/O via queue.sync) before updating the RAM
    // mirror, so this one genuinely blocks and is offloaded.
    protected.post("history") { req async throws -> Response in
        let entry = try req.content.decode(HistoryEntry.self)

        try await offload {
            if entry.fullyPlayed {
                try historyWriter.writePlay(of: entry.hash,
                                            at: Date(timeIntervalSince1970: Double(entry.time)))
            } else {
                try historyWriter.writeSkip(of: entry.hash,
                                            at: Date(timeIntervalSince1970: Double(entry.time)))
            }
        }
        return Response(status: .ok)
    }

}

private func historyResponse(_ load: @escaping @Sendable () -> PlayingHistory) async throws -> Response {
    let data = try await offload { try JSONEncoder().encode(load()) }
    var headers = HTTPHeaders()
    headers.contentType = .json
    return Response(status: .ok, headers: headers, body: .init(data: data))
}

// the furthest ahead /playuntil will fill the queue
private let playUntilHorizon: TimeInterval = 24 * 60 * 60

func playerRoutes(_ protected: any RoutesBuilder) throws {

    // Play a track by hash.
    // curl -H Authorization:<token> localhost:8080/play/8ba165d9fe8f1050687dfa0f34ab42df6a29e72c
    protected.get("play", ":sha1") { req -> AudioTrack in
        let authControl = AuthController(pairing: pairingService, trackFinder: trackFinder)
        return try authControl.track(from: req) { track, _ in
            audioPlayer.play(sha1Hash: track.SHA1)
            return track
        }
    }

    // Queue a list of tracks in order. All of them or, when any is unknown, none.
    // curl -H Authorization:<token> -H 'content-type: application/json' -d '["<sha1>","<sha1>"]' localhost:8080/play
    protected.on(.POST, "play", body: .collect(maxSize: "4mb")) { req -> Response in
        let hashes = try req.content.decode([String].self)
        guard hashes.allSatisfy({ trackFinder.track(forHash: $0) != nil }) else {
            // not 404: clients take that to mean a server without this route
            throw Abort(.unprocessableEntity, reason: "unknown track")
        }
        audioPlayer.play(sha1Hashes: hashes)
        return Response(status: .ok)
    }

    // Play a randomly selected track.
    // curl -H Authorization:<token> localhost:8080/rand
    protected.get("rand") { req -> AudioTrack in
        return try playOne(of: Array(trackFinder.tracks.keys))
    }

    // Play a randomly selected track by a given artist (see TrackFinder.hashes)
    // curl -H Authorization:<token> localhost:8080/rand/Queen
    protected.get("rand", ":artist") { req -> AudioTrack in
        guard let artist = req.parameters.get("artist") else { throw Abort(.notFound) }
        return try playOne(of: trackFinder.hashes(forArtist: artist))
    }

    // Play a randomly selected track that hasn't been played before, or, when
    // they all have, one of those played longest ago (see NewRandomPick)
    // curl -H Authorization:<token> localhost:8080/newrand
    protected.get("newrand") { req -> AudioTrack in
        return try playNewRandom(from: Array(trackFinder.tracks.keys))
    }

    // The same, for a given artist
    // curl -H Authorization:<token> localhost:8080/newrand/Queen
    protected.get("newrand", ":artist") { req -> AudioTrack in
        guard let artist = req.parameters.get("artist") else { throw Abort(.notFound) }
        return try playNewRandom(from: trackFinder.hashes(forArtist: artist))
    }

    // clear the playing queue, leaving only the currently playing song in place
    // curl -H Authorization:<token> localhost:8080/stop
    protected.get("stop") { req -> Response in
        audioPlayer.clearQueue()
        return Response(status: .ok)
    }

    // XXX this endpoint can likely go away, replaced by the one below
    // Stop playing the currently playing song, referenced by sha1; 404 if it
    // isn't the one playing
    // curl -H Authorization:<token> localhost:8080/stop/8ba165d9fe8f1050687dfa0f34ab42df6a29e72c
    protected.get("stop", ":sha1") { req -> Response in
        let authControl = AuthController(pairing: pairingService, trackFinder: trackFinder)
        let hash = try authControl.track(from: req) { track, _ in track.SHA1 }
        // waits for the player's queue
        guard try await offload({ audioPlayer.skip(sha1Hash: hash) }) else {
            throw Abort(.notFound, reason: "not the playing track")
        }
        return Response(status: .ok)
    }

    // Stop playing a particular track at an index; -1 is the playing track.
    // 404 if that isn't the one playing, 400 if the index no longer holds it.
    // curl -H Authorization:<token> localhost:8080/stop/8ba165d9fe8f1050687dfa0f34ab42df6a29e72c/3
    protected.get("stop", ":sha1", ":index") { req -> Response in
        Log.d("stop at index")
        let authControl = AuthController(pairing: pairingService, trackFinder: trackFinder)
        let hash = try authControl.track(from: req) { track, _ in track.SHA1 }
        guard let index = req.parameters.get("index").flatMap({ Int($0) }) else {
            throw Abort(.badRequest)
        }
        Log.d("index \(index)")
        // index -1 waits for the player's queue
        guard try await offload({ audioPlayer.stopPlaying(sha1Hash: hash, atIndex: index) }) else {
            if index == -1 { throw Abort(.notFound, reason: "not the playing track") }
            throw Abort(.badRequest, reason: "the queue has changed")
        }
        return Response(status: .ok)
    }

    protected.get("move", ":sha1", ":start", ":destination") { req -> PlayingQueue in
        let authControl = AuthController(pairing: pairingService, trackFinder: trackFinder)
        return try authControl.track(from: req) { track, _ in
            if let startParam = req.parameters.get("start"),
               let destParam = req.parameters.get("destination"),
               let start = Int(startParam),
               let dest = Int(destParam)
            {
                if audioPlayer.move(track: track, fromIndex: start, toIndex: dest) {
                    return listQueue()
                } else {
                    throw Abort(.badRequest)
                }
            } else {
                throw Abort(.badRequest)
            }
        }
    }

    // Pause playing
    // curl -H Authorization:<token> localhost:8080/pause
    protected.get("pause") { req -> Response in
        audioPlayer.pause()
        return Response(status: .ok)
    }

    // Resume playing
    // curl -H Authorization:<token> localhost:8080/resume
    protected.get("resume") { req -> Response in
        audioPlayer.resume()
        return Response(status: .ok)
    }

    // Switch Play Forever on or off. On with nothing playing or queued, a song
    // is started.
    // curl -H Authorization:<token> -H 'content-type: application/json' -d '{"enabled":true}' localhost:8080/playforever
    protected.post("playforever") { req async throws -> Response in
        let body = try req.content.decode(PlayForever.self)
        try await offload { try savePlayForever(body.enabled) }
        let state = audioPlayer.playbackState
        if body.enabled, state.playingTrack == nil, state.trackQueue.isEmpty {
            // resume() unpauses, and asks for a pick
            audioPlayer.resume()
        }
        return Response(status: .ok)
    }

    // Shuffle the order of the playing queue
    // curl -H Authorization:<token> localhost:8080/shuffle
    protected.get("shuffle") { req -> Response in
        audioPlayer.shuffleQueue()
        return Response(status: .ok) // XXX return the shuffled queue?
    }

    // Json list of the current queue of playing songs
    // curl -H Authorization:<token> localhost:8080/resume
    protected.get("queue") { req -> PlayingQueue in
        return listQueue()
    }

    // Current per-channel output loudness (0...1) of the server's own playback,
    // for the clients' vacuum-tube VU meter. Cheap and stateless; a client polls
    // it a few times a second while the server is the one playing. A player that
    // can't measure its output reports `available: false` and the meter rests.
    // curl -H Authorization:<token> localhost:8080/levels
    protected.get("levels") { req -> AudioLevels in
        return audioPlayer.outputLevels
    }

    // Single push channel replacing the /levels, /queue and /history polling: a
    // client opens this WebSocket and the server pushes VU levels (~20 Hz while
    // playing), the playing queue (on change) with position ticks (~2 Hz while
    // playing), and the play history (on change). Nothing is sent while idle, so
    // an idle connection is silent. See StreamSession. Registered on `protected`,
    // so AuthMiddleware gates the HTTP upgrade request itself: an unauthorized
    // request gets a normal 401 response and the socket never upgrades (verified
    // empirically — see the F70 commit message). The in-closure check below is a
    // second, redundant belt-and-suspenders guard (same rule: loopback or token)
    // kept from before the middleware existed, using the non-throwing form since
    // by this point we're already committed to the WebSocket protocol.
    protected.webSocket("stream") { req, ws in
        let authControl = AuthController(pairing: pairingService, trackFinder: trackFinder)
        guard authControl.authorizes(req) else {
            _ = ws.close(code: .policyViolation)
            return
        }
        // a device removed while connected loses the socket too
        let loopback = isLoopback(req)
        let token = req.headers.first(name: "Authorization")
        ws.pingInterval = streamPingInterval
        req.application.streamSockets.add(ws)
        let session = StreamSession(ws: ws) {
            isTrusted(loopback: loopback, credential: token, pairing: pairingService)
        }
        session.start()
        // retains `session` until the socket closes, then tears down its timer
        ws.onClose.whenComplete { _ in session.stop() }
    }

    // Fill the queue with random tracks up to (but not exceeding) the given Unix timestamp,
    // looking at most `playUntilHorizon` ahead.
    // curl -H Authorization:<token> localhost:8080/playuntil/1750000000
    // NOTE (F32 scoping): despite being named in the audit's callout list, this
    // handler only touches in-RAM audioPlayer/trackFinder state (no JukeboxDatabase
    // or filesystem calls) — same category as /queue, /move, /shuffle — so there is
    // no blocking work here worth suspending for; left as a plain sync handler.
    protected.get("playuntil", ":timestamp") { req -> PlayingQueue in
        guard let timestampStr = req.parameters.get("timestamp"),
              let targetTimestamp = Double(timestampStr),
              targetTimestamp.isFinite
        else { throw Abort(.badRequest) }

        let targetDate = Date(timeIntervalSince1970: targetTimestamp)
        let now = Date()
        guard targetDate > now else { return listQueue() }

        let secondsUntilTarget = min(targetDate.timeIntervalSince(now), playUntilHorizon)

        var queuedDuration: TimeInterval = 0
        // read once: each read copies the queue, and membership is checked per candidate
        let queue = audioPlayer.trackQueue
        var queued = Set(queue)
        if let playingTrack = audioPlayer.playingTrack {
            queued.insert(playingTrack.SHA1)
            let trackDuration = audioPlayer.playingTrackDuration ?? playingTrack.timeInterval ?? 0
            let position = audioPlayer.playingTrackPosition ?? 0
            queuedDuration += max(0, trackDuration - position)
        }
        for hash in queue {
            if let track = trackFinder.audioTrack(forHash: hash),
               let duration = track.timeInterval
            {
                queuedDuration += duration
            }
        }

        var timeToFill = secondsUntilTarget - queuedDuration
        guard timeToFill > 0 else { return listQueue() }

        let candidates = Array(trackFinder.tracks.keys).shuffled()
        for hash in candidates {
            guard timeToFill > 0 else { break }
            if !queued.contains(hash),
               let track = trackFinder.audioTrack(forHash: hash),
               let duration = track.timeInterval,
               duration > 0,
               duration <= timeToFill
            {
                audioPlayer.play(sha1Hash: hash)
                timeToFill -= duration
            }
        }

        return listQueue()
    }
}

// Snapshot of the server's current playing queue. File-scope so the /queue route
// and the /stream push (StreamSession) build it the same way.
@Sendable func listQueue() -> PlayingQueue {
    let state = audioPlayer.playbackState
    var tracks: [AudioTrack] = []
    if let playingTrack = state.playingTrack as? AudioTrack {
        tracks.append(playingTrack)
    }
    for trackHash in state.trackQueue {
        if let track = trackFinder.audioTrack(forHash: trackHash) as? AudioTrack {
            tracks.append(track)
        }
    }
    return PlayingQueue(isPaused: state.isPaused,
                        tracks: tracks,
                        playingTrackDuration: state.playingTrackDuration,
                        playingTrackPosition: audioPlayer.playingTrackPosition,
                        playForever: playForeverSetting.withLock { $0 })
}

/// Queues one of `hashes` at random; 404 when there is nothing to choose from.
private func playOne(of hashes: [String]) throws -> AudioTrack {
    guard let hash = hashes.randomElement(),
          let audioTrack = trackFinder.audioTrack(forHash: hash) as? AudioTrack
    else { throw Abort(.notFound) }
    audioPlayer.play(sha1Hash: hash)
    return audioTrack
}

/// Queues the NewRandomPick of `hashes`; 404 when none can be played.
private func playNewRandom(from hashes: [String]) throws -> AudioTrack {
    guard let audioTrack = newRandomTrack(from: hashes) else {
        Log.w("no track available for new random")
        throw Abort(.notFound)
    }
    audioPlayer.play(sha1Hash: audioTrack.SHA1)
    return audioTrack
}

/// The NewRandomPick of `hashes`, leaving out what is playing or queued.
private func newRandomTrack(from hashes: [String]) -> AudioTrack? {
    let lastHeard = history.lastHeard()
    guard let hash = NewRandomPick.pick(from: hashes,
                                        lastHeard: { lastHeard[$0] },
                                        isUsable: { !isInQueue($0) })
    else { return nil }
    return trackFinder.audioTrack(forHash: hash) as? AudioTrack
}

/// What the audio player plays next when it runs out; nil while Play Forever is
/// off. Called on the player's queue.
func playForeverPick() -> String? {
    guard playForeverSetting.withLock({ $0 }) else { return nil }
    return newRandomTrack(from: Array(trackFinder.tracks.keys))?.SHA1
}

private func isInQueue(_ hash: String) -> Bool {
    if let playingTrack = audioPlayer.playingTrack,
       playingTrack.SHA1 == hash
    {
        return true
    }

    for queueHash in audioPlayer.trackQueue {
        if queueHash == hash { return true }
    }

    return false
}

// server-side clamp so a client can't request an extreme (clipping / silencing)
// gain. Boost is the point of the feature; a little cut is allowed too.
private let volumeDecibelLimit = 24.0

// the master knob only attenuates: 0 dB = full volume, down to this many dB of cut.
private let masterReductionLimit = 30.0

// Runs a volume write off the event loop, answering 400 when the request's
// scope or the fields it needs are wrong.
private func rejectingInvalidScope(_ work: @escaping @Sendable () throws -> Void) async throws {
    do {
        try await offload(work)
    } catch JukeboxDatabaseError.invalidScope(let reason) {
        throw Abort(.badRequest, reason: reason)
    }
}

func volumeRoutes(_ protected: any RoutesBuilder) throws {

    // list every stored volume adjustment
    // curl -H Authorization:<token> localhost:8080/volume
    // F32: jukeboxDatabase.allVolumeAdjustments() is a real synchronous SQLite
    // read (via queue.sync); offloaded so the event loop isn't blocked for it.
    protected.get("volume") { req async throws -> [VolumeAdjustment] in
        return try await offload {
            try jukeboxDatabase.allVolumeAdjustments().map {
                VolumeAdjustment(scope: $0.scope, sha1: $0.sha1,
                                 artist: $0.artist, album: $0.album, decibels: $0.decibels)
            }
        }
    }

    // the effective (saved) gain for a SPECIFIC track, so a client can pre-fill
    // its volume control. Resolves precedence track > album > artist; 0 dB if none.
    // Keyed by the track's own sha1 (not "what's playing") so it is correct even
    // when the client plays locally or the sheet is about a queued/other track.
    // curl -H Authorization:<token> localhost:8080/volume/for/8ba165d9fe8f1050687dfa0f34ab42df6a29e72c
    // F32: effectiveGainDecibels does a real synchronous SQLite read; offloaded.
    protected.get("volume", "for", ":sha1") { req async throws -> VolumeAdjustment in
        guard let sha1 = req.parameters.get("sha1") else { throw Abort(.badRequest) }
        let db = try await offload { jukeboxDatabase.effectiveGainDecibels(forHash: sha1) }
        return VolumeAdjustment(scope: "track", sha1: sha1, artist: nil, album: nil, decibels: db)
    }

    // live audition: set the currently-playing track's gain right now, WITHOUT
    // persisting. Used while the user drags the volume (or master) slider so they
    // can hear it. The client sends the COMBINED per-track + master level, which can
    // dip well below the ±24 dB per-scope limit, so the low end is only bounded by
    // the audio pipeline's -96 dB floor; boost is still capped.
    // curl -H Authorization:<token> localhost:8080/volume/live/6.5
    // NOTE (F32 scoping): only touches in-RAM audioPlayer state, no DB — left sync.
    protected.get("volume", "live", ":decibels") { req -> Response in
        // "nan" parses, and min/max would turn it into the loudest gain
        guard let raw = req.parameters.get("decibels"), let db = Double(raw), db.isFinite else {
            throw Abort(.badRequest)
        }
        audioPlayer.setLivePlaybackGain(decibels: max(-96, min(volumeDecibelLimit, db)))
        return Response(status: .ok)
    }

    // set (upsert) one adjustment
    // curl -H Authorization:<token> -H 'content-type: application/json' -d '{"scope":"track","sha1":"…","decibels":6}' localhost:8080/volume
    // F32: setVolumeAdjustment is a real synchronous SQLite write; offloaded.
    protected.post("volume") { req async throws -> Response in
        let adj = try req.content.decode(VolumeAdjustment.self)
        let clamped = max(-volumeDecibelLimit, min(volumeDecibelLimit, adj.decibels))
        try await rejectingInvalidScope {
            try jukeboxDatabase.setVolumeAdjustment(scope: adj.scope, sha1: adj.sha1,
                                                    artist: adj.artist, album: adj.album,
                                                    decibels: clamped,
                                                    at: Date().timeIntervalSince1970)
        }
        return Response(status: .ok)
    }

    // clear one adjustment (reset to 0 dB). Same body shape; decibels ignored.
    // curl -H Authorization:<token> -H 'content-type: application/json' -d '{"scope":"track","sha1":"…","decibels":0}' localhost:8080/volume/clear
    // F32: clearVolumeAdjustment is a real synchronous SQLite write; offloaded.
    protected.post("volume", "clear") { req async throws -> Response in
        let adj = try req.content.decode(VolumeAdjustment.self)
        try await rejectingInvalidScope {
            try jukeboxDatabase.clearVolumeAdjustment(scope: adj.scope, sha1: adj.sha1,
                                                      artist: adj.artist, album: adj.album)
        }
        return Response(status: .ok)
    }

    // the global master gain (dB, <= 0). Applied on top of every per-track gain, so
    // clients read it to fill the top-level master control. 0 dB = full volume.
    // curl -H Authorization:<token> localhost:8080/volume/master
    // F32: masterGainDecibels reads through the database's `meta` table
    // synchronously; offloaded.
    protected.get("volume", "master") { req async throws -> MasterVolume in
        let db = try await offload { try jukeboxDatabase.masterGainDecibels() }
        return MasterVolume(decibels: db)
    }

    // set the global master gain. Clamped reduction-only: -30 dB … 0 dB (full), so
    // the master can only cut from full volume, never boost.
    // curl -H Authorization:<token> -H 'content-type: application/json' -d '{"decibels":-6}' localhost:8080/volume/master
    // F32: setMasterGainDecibels is a real synchronous SQLite write; offloaded.
    protected.post("volume", "master") { req async throws -> Response in
        let mv = try req.content.decode(MasterVolume.self)
        let clamped = max(-masterReductionLimit, min(0, mv.decibels))
        try await offload {
            try jukeboxDatabase.setMasterGainDecibels(clamped)
        }
        return Response(status: .ok)
    }
}

// Registered on the unauthenticated builder: a client may ask what it is talking
// to before it has paired.
func versionRoutes(_ open: any RoutesBuilder,
                   build: DJukeboxBuildInfo? = serverBuildInfo) throws
{
    open.get("version") { _ -> VersionInfo in
        VersionInfo(name: DJukeboxVersion.serverName, version: DJukeboxVersion.current,
                    build: build?.build, commit: build?.commit, date: build?.date)
    }
}

// The body of POST /liveactivity/token.
struct LiveActivityTokenBody: Content {
    let activityId: String
    let token: String
}

// The client registers the push token of its running Live Activity here, so the
// server can update the lock screen while the app is suspended.
func liveActivityRoutes(_ protected: any RoutesBuilder) throws {
    // curl -H Authorization:<token> -H 'content-type: application/json' -d '{"activityId":"…","token":"<hex>"}' localhost:8080/liveactivity/token
    protected.post("liveactivity", "token") { req async throws -> Response in
        let body = try req.content.decode(LiveActivityTokenBody.self)
        guard !body.activityId.isEmpty, !body.token.isEmpty else { throw Abort(.badRequest) }
        let device = PairingService.deviceId(forCredential: req.headers.first(name: "Authorization"))
        try await offload {
            try jukeboxDatabase.upsertLiveActivityToken(
                deviceId: device, activityId: body.activityId, token: body.token,
                at: Date().timeIntervalSince1970)
        }
        return Response(status: .ok)
    }

    // curl -X DELETE -H Authorization:<token> localhost:8080/liveactivity/token/<activityId>
    protected.delete("liveactivity", "token", ":activityId") { req async throws -> Response in
        guard let activityId = req.parameters.get("activityId") else { throw Abort(.badRequest) }
        try await offload { try jukeboxDatabase.deleteLiveActivityToken(activityId: activityId) }
        return Response(status: .ok)
    }
}

func routes(_ app: Application) throws {

    // Every route that used to open with `AuthController(...).headerAuth`/`track`/
    // `trackFromPath` (the ~30 sites in this file, ~3 more in PairingController.swift)
    // now lives on this group instead, gated once by AuthMiddleware rather than
    // per-handler. AuthMiddleware accepts EITHER the `Authorization` header OR an
    // `auth` path parameter, so /stream/:auth/:sha1 (whose token travels in the
    // path) is registered here too rather than needing a separate ungated route.
    let protected = app.grouped(AuthMiddleware(pairing: pairingService))

    try trackServingRoutes(protected)
    try historyRoutes(protected)
    try playerRoutes(protected)
    try queueTransferRoutes(protected)
    try volumeRoutes(protected)
    try pairingRoutes(app, protected: protected)
    try liveActivityRoutes(protected)
    try versionRoutes(app)
}

