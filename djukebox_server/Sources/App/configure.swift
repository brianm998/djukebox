import Vapor
import Crypto
import CryptoKit
import DJukeboxCommon
import os

let trackFinder/*: TrackFinderType*/ = TrackFinder()

let history = History()

// the encoded body of GET /tracks, re-encoded only after the catalog changes
let catalogCache = CatalogCache(trackFinder: trackFinder)

// The persistent store of record for the track catalog and play history. Opened
// eagerly here (file-scope `let`s initialise lazily on first access, and the
// data dependency below guarantees the database is ready before any writer
// touches it). `try!` = fail fast at launch if the database can't be opened.
let jukeboxDatabase = try! JukeboxDatabase(path: databasePath)

let historyWriter = HistoryWriter(database: jukeboxDatabase, history: history)

// Supplies the audio player with the effective per-track gain (dB), resolved
// from the database with precedence track > album > artist. Same shape as
// HistoryWriter: a thin, database-backed conformer to a DJukeboxCommon protocol.
let volumeAdjustments = VolumeAdjustmentProvider(database: jukeboxDatabase)

// advertises this server on the local network via mDNS / Bonjour.
// nonisolated(unsafe): assigned once when the server starts listening and only
// retained thereafter (nothing reads it back concurrently).
nonisolated(unsafe) var serviceAdvertiser: ServiceAdvertiser?

// Owns the device-pairing state: the set of tokens belonging to already-paired
// devices (seeded from the database) plus the short-lived table of pending
// pairing requests. Loopback clients are trusted without a token; everyone on the
// WiFi must pair. Lazily initialised, so it is built after `jukeboxDatabase`.
let pairingService = PairingService(database: jukeboxDatabase,
                                    tokenHashes: (try? jukeboxDatabase.loadPairedTokenHashes()) ?? [])

// nonisolated(unsafe) var: only so tests can swap in a fake that never plays
// audio; the server itself never reassigns it.
nonisolated(unsafe) var audioPlayer: any AudioPlayerType & Sendable = MacAudioPlayer(trackFinder: trackFinder,
                                                                                     historyWriter: historyWriter,
                                                                                     volumeSource: volumeAdjustments,
                                                                                     pickWhenRunOut: { playForeverPick() })

// The Play Forever setting, as stored in the database: read on the audio
// player's queue and by every queue snapshot.
let playForeverSetting = OSAllocatedUnfairLock(initialState: false)
// so that concurrent changes leave the database and the setting agreeing
private let playForeverWriteLock = NSLock()

func savePlayForever(_ enabled: Bool) throws {
    try playForeverWriteLock.withLock {
        try jukeboxDatabase.setPlayForever(enabled)
        playForeverSetting.withLock { $0 = enabled }
    }
}

/// Reads the stored setting; off when it can't be read. Starts nothing.
func loadPlayForever() {
    let enabled: Bool
    do {
        enabled = try jukeboxDatabase.playForever()
    } catch {
        Log.e("could not read the Play Forever setting, leaving it off: \(error)")
        enabled = false
    }
    playForeverSetting.withLock { $0 = enabled }
}

// where the music (and its *.json sidecars) live
let musicDir = ProcessInfo.processInfo.environment["DJUKEBOX_MUSIC_DIR"] ?? "/qp/mp3/"

// legacy play-history text files, imported into the database once on first run.
// Set but empty means there are none.
let historyDir = ProcessInfo.processInfo.environment["DJUKEBOX_HISTORY_DIR"] ?? "/qp/mp3/playing_history"

// the sqlite database file. Defaults to db.sqlite in the working directory
// (already in .gitignore); override with DJUKEBOX_DB_PATH.
let databasePath = ProcessInfo.processInfo.environment["DJUKEBOX_DB_PATH"] ?? "db.sqlite"

// Writes play/skip events through to the database (the store of record) first,
// then updates the in-RAM history mirror. A failed database write propagates so
// callers (POST /history, the audio player) can report it; the in-RAM mirror is
// only touched when a row was added (not for a repeat of a stored event, such as
// a retried upload) and is rebuilt from the database on the next restart.
// @unchecked Sendable: immutable references to two collaborators that are
// themselves internally synchronized (JukeboxDatabase's serial queue, History's lock).
public final class HistoryWriter: HistoryWriterType, @unchecked Sendable {
    let database: JukeboxDatabase
    let history: History

    init(database: JukeboxDatabase, history: History) {
        self.database = database
        self.history = history
    }

    public func writePlay(of sha1: String, at date: Date) throws {
        if try database.recordPlay(of: sha1, at: date.timeIntervalSince1970) {
            history.recordPlay(of: sha1, at: date)
        }
    }

    public func writeSkip(of sha1: String, at date: Date) throws {
        if try database.recordSkip(of: sha1, at: date.timeIntervalSince1970) {
            history.recordSkip(of: sha1, at: date)
        }
    }
}

// Database-backed source of the per-track playback gain the audio player applies.
// @unchecked Sendable: an immutable reference to JukeboxDatabase, which is itself
// internally synchronized by its serial queue.
public final class VolumeAdjustmentProvider: VolumeAdjustmentSource, @unchecked Sendable {
    let database: JukeboxDatabase

    init(database: JukeboxDatabase) {
        self.database = database
    }

    public func gainDecibels(forHash sha1: String) -> Double {
        // the per-track/album/artist gain, plus the global master attenuation, so
        // the top-level knob composes with the per-scope adjustments.
        let master: Double
        do {
            master = try database.masterGainDecibels()
        } catch {
            // playback must not break: play at full master volume
            Log.e("could not read the master volume: \(error)")
            master = 0
        }
        return database.effectiveGainDecibels(forHash: sha1) + master
    }
}

// Where the library is rescanned after startup, one scan at a time.
let libraryScanQueue = DispatchQueue(label: "djukebox.library-scan", qos: .userInitiated)

/// Returns once every rescan started so far has finished.
func waitForLibraryScan() async {
    await withCheckedContinuation { continuation in
        libraryScanQueue.async { continuation.resume() }
    }
}

/// Thrown when DJUKEBOX_REQUIRE_MUSIC_DIR=1 and the music dir is not usable yet.
public struct MusicDirectoryUnavailable: Error, CustomStringConvertible {
    public let path: String
    public let reason: String
    public var description: String { "music directory \(path) is unavailable: \(reason)" }
}

/// Verifies that `path` exists, is a directory and has at least one entry
/// (an unmounted volume's mount point is typically empty).
public func checkMusicDirectory(_ path: String) throws {
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
        throw MusicDirectoryUnavailable(path: path, reason: "does not exist")
    }
    guard isDir.boolValue else {
        throw MusicDirectoryUnavailable(path: path, reason: "not a directory")
    }
    let entries: [String]
    do {
        entries = try FileManager.default.contentsOfDirectory(atPath: path)
    } catch {
        throw MusicDirectoryUnavailable(path: path, reason: "cannot be read: \(error)")
    }
    guard !entries.isEmpty else {
        throw MusicDirectoryUnavailable(path: path, reason: "is empty (volume not mounted?)")
    }
}

/// The one-time import of the legacy .txt history. Unless all of it can be read,
/// nothing is marked imported and the next start tries again. That includes a
/// missing folder, which may only be on a volume that is not mounted yet.
/// An empty `directory` means there is no legacy history: nothing is read or
/// marked, so naming a folder later still imports it.
func importLegacyHistoryIfNeeded(into database: JukeboxDatabase, from directory: String) {
    guard !directory.isEmpty, !database.isLegacyHistoryImported() else { return }
    do {
        try database.importLegacyHistory(History.legacyEvents(inDirectory: directory))
    } catch {
        Log.e("legacy history not imported from \(directory), will retry at next start: \(error)")
    }
}

// configures your application
public func configure(_ app: Application) throws {
    Log.i("\(DJukeboxVersion.serverName) server \(DJukeboxVersion.current) "
          + "(build \(serverBuildInfo?.build ?? "none"), "
          + "commit \(serverBuildInfo?.commit ?? "unknown"), "
          + "dated \(serverBuildInfo?.date ?? "unknown")) starting")

    // under launchd, fail (and let launchd retry) rather than come up with an
    // empty catalog when the music volume isn't mounted yet. Checked before the
    // database is opened or anything is advertised.
    if ProcessInfo.processInfo.environment["DJUKEBOX_REQUIRE_MUSIC_DIR"] == "1" {
        do {
            try checkMusicDirectory(musicDir)
        } catch {
            Log.e("\(error)")
            throw error
        }
    }

    // serve the stored catalog at once, then reconcile it with the disk in the
    // background (incremental: only reads the *.json sidecars, and the audio
    // files without one, that are new or whose modification time changed).
    do {
        try jukeboxDatabase.loadStoredCatalog(into: trackFinder)
    } catch {
        Log.e("could not load the stored catalog: \(error)")
    }
    Log.d("catalog: \(trackFinder.tracks.count) stored tracks (db tracks=\(jukeboxDatabase.count(ofTable: "tracks")))")
    libraryScanQueue.async {
        jukeboxDatabase.reconcile(musicDir: musicDir, into: trackFinder)
    }

    importLegacyHistoryIfNeeded(into: jukeboxDatabase, from: historyDir)

    // load the persisted play history into the in-RAM mirror
    do {
        let loaded = try jukeboxDatabase.loadHistory()
        history.load(plays: loaded.plays, skips: loaded.skips)
        Log.d("history: \(jukeboxDatabase.count(ofTable: "play_history")) events across \(history.plays.count) tracks")
    } catch {
        Log.e("could not load history from database: \(error)")
    }

    loadPlayForever()

    // advertise this server on the local network so clients can find it via mDNS
    // instead of a hardcoded IP address. Happens once the server has bound.
    announceAfterBinding(app)

    // build pairing state (token set loaded from the database)
    Log.d("pairing: \(jukeboxDatabase.count(ofTable: "paired_clients")) paired device(s); loopback is trusted without pairing")
    _ = pairingService

    // Live Activity push: only when APNs is configured
    configureLiveActivityPush(app)

    // keep tokens out of the log; ahead of the default logging middleware
    app.middleware.use(TokenRedactionMiddleware(), at: .beginning)

    // refuse web pages and rebound host names, before any route runs
    app.middleware.use(ForeignRequestMiddleware())

    // register routes
    try routes(app)
}

// Announces the server over mDNS each time it starts listening, with the port it
// actually bound: `serve -p` is only applied after configure() has run.
func announceAfterBinding(_ app: Application,
                          announce: @escaping @Sendable (Int) -> Void = advertiseService)
{
    // created here, before any request can ask for it
    let streamSockets = app.streamSockets
    app.servers.use { app in
        AnnouncingServer(base: app.http.server.shared, announce: announce,
                         streamSockets: streamSockets)
    }
}

@Sendable func advertiseService(port: Int) {
    let advertiser = ServiceAdvertiser(name: DJukeboxVersion.serverName,
                                       type: "_djukebox._tcp.",
                                       port: port)
    advertiser.start()
    serviceAdvertiser = advertiser
}

// Starts the Live Activity pusher when every APNs variable is present;
// otherwise logs once that it is off and makes no APNs calls.
func configureLiveActivityPush(_ app: Application,
                               environment: [String: String] = ProcessInfo.processInfo.environment)
{
    guard let settings = APNSSettings(environment: environment) else {
        Log.i("Live Activity push is off (set DJUKEBOX_APNS_KEY_FILE, _KEY_ID and _TEAM_ID to enable)")
        return
    }
    do {
        let sender = try APNSLiveActivitySender.install(on: app, settings: settings)
        let pusher = LiveActivityPusher(sender: sender, database: jukeboxDatabase)
        liveActivityPusher = pusher
        Task { await pusher.start() }
        Log.i("Live Activity push is on (\(settings.environment.rawValue), topic \(settings.topic))")
    } catch {
        Log.e("Live Activity push is off: could not set up APNs: \(error)")
    }
}
