import Foundation
import CSQLite
import DJukeboxCommon

// SQLITE_TRANSIENT tells sqlite to copy bound text/blob immediately, instead of
// holding the (transient) pointer Swift hands it for the duration of the call.
// The macro is a function-pointer cast that does not bridge to Swift, so define
// it here.
private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum JukeboxDatabaseError: Error {
    case open(String)
    case prepare(String)
    case step(String)
    case notADirectory(String)
    case outsideMusicDirectory(String)
    // the client named no usable volume scope, or left out a field it needs
    case invalidScope(String)
}

/// What one `ingest` did: how many tracks it added or updated, and why each of
/// the rest was left out.
public struct IngestReport: Codable, Sendable {
    public let ingested: Int
    public let failures: [String]
}

private struct MissingAudioFile: Error, CustomStringConvertible {
    let path: String
    var description: String { "audio file missing: \(path)" }
}

private struct EscapingFilename: Error, CustomStringConvertible {
    let filename: String
    var description: String { "Filename leaves the sidecar's directory: \(filename)" }
}

/// Which file a path leads to, however it is spelled (letter case, Unicode
/// normalisation, symlinks).
private struct FileIdentity: Hashable {
    let device: dev_t
    let inode: ino_t
}

/// Nil, with `errno` set, when there is nothing that can be looked at.
private func fileStatus(_ path: String)
  -> (identity: FileIdentity, mtime: Double, isRegular: Bool)?
{
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    return (FileIdentity(device: info.st_dev, inode: info.st_ino),
            Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9,
            info.st_mode & S_IFMT == S_IFREG)
}

/// The names of the folders between `root` and the file.
private func folders(of file: URL, below root: URL) -> [String] {
    guard let parent = resolvedPath(file.deletingLastPathComponent().path),
          let top = resolvedPath(root.path),
          parent.hasPrefix(top + "/") else { return [] }
    return parent.dropFirst(top.count + 1).split(separator: "/").map(String.init)
}

/// Whether a sidecar's `Filename` names something below the sidecar's own
/// directory. Any ".." is refused: after a symlink it need not lead back.
private func staysInDirectory(_ filename: String) -> Bool {
    let parts = filename.split(separator: "/").filter { $0 != "." }
    return !parts.isEmpty && !parts.contains("..")
}

/// `path` with every symlink and ".." resolved, as the kernel would follow it;
/// nil when there is nothing there.
private func resolvedPath(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// A small synchronous SQLite store: the persistent record of the track catalog
/// and the play history. All access is funnelled through one private serial
/// queue, so it is safe to call from event-loop threads, the audio player's
/// timer thread, and `configure()` alike. We intentionally do NOT use Fluent:
/// every call site here is synchronous and completion-expecting, and bridging
/// async futures into them would either trap on an event loop or force the
/// shared player protocols to become async.
// @unchecked Sendable: the sqlite handle and all access are funnelled through the
// private serial `queue` (see the type doc above), so it is safe to share.
public final class JukeboxDatabase: @unchecked Sendable {

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "djukebox-database")
    // held for the whole of a reconcile or an ingest, so a reconcile never
    // replaces the catalog with one that predates a concurrent ingest.
    // Taken before `queue`, never from inside it.
    private let catalogLock = NSLock()

    /// Reusable model for a row that needs (re)writing during reconciliation.
    private struct ScannedFile {
        let track: AudioTrack
        // the sidecar, or the audio file itself when it was read directly
        let jsonPath: String
        let jsonMtime: Double
        let audioPath: String
        var isDirect: Bool { jsonPath == audioPath }
    }

    // how many directly read files are saved and published at a time
    var directBatchSize = 50
    // called after each such batch; only so tests can look in mid-scan
    var afterDirectBatch: (() -> Void)?

    public init(path: String) throws {
        try queue.sync {
            let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
            if sqlite3_open_v2(path, &db, flags, nil) != SQLITE_OK {
                let msg = String(cString: sqlite3_errmsg(db))
                throw JukeboxDatabaseError.open("could not open \(path): \(msg)")
            }
            sqlite3_busy_timeout(db, 5000)
            try execOnQueue("PRAGMA foreign_keys = ON;")
            // WAL improves concurrent-read durability; the pragma returns a row,
            // so run it through prepare/step rather than exec.
            try stepPragmaOnQueue("PRAGMA journal_mode = WAL;")
            try createSchemaOnQueue()
            try migrateLegacyColumnNamesOnQueue()
        }
        Log.i("opened database at \(path)")
    }

    deinit {
        if let db { sqlite3_close_v2(db) }
    }

    // MARK: - schema

    private func createSchemaOnQueue() throws {
        try execOnQueue("""
        CREATE TABLE IF NOT EXISTS tracks (
          sha1 TEXT PRIMARY KEY, credit TEXT NOT NULL, artist TEXT NOT NULL, album TEXT,
          conductor TEXT, title TEXT NOT NULL, filename TEXT NOT NULL, duration TEXT,
          audio_bitrate TEXT, sample_rate TEXT, track_number TEXT, genre TEXT,
          year TEXT, original_date TEXT,
          available INTEGER NOT NULL DEFAULT 1, first_seen REAL NOT NULL, last_seen REAL NOT NULL);

        CREATE TABLE IF NOT EXISTS track_files (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          sha1 TEXT NOT NULL REFERENCES tracks(sha1) ON DELETE CASCADE,
          json_path TEXT NOT NULL UNIQUE, json_mtime REAL NOT NULL, audio_path TEXT NOT NULL,
          available INTEGER NOT NULL DEFAULT 1, first_seen REAL NOT NULL, last_seen REAL NOT NULL);
        CREATE INDEX IF NOT EXISTS idx_track_files_sha1 ON track_files(sha1);

        CREATE TABLE IF NOT EXISTS play_history (
          id INTEGER PRIMARY KEY AUTOINCREMENT, sha1 TEXT NOT NULL,
          played_at REAL NOT NULL, fully_played INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS idx_play_history_time ON play_history(played_at);
        CREATE UNIQUE INDEX IF NOT EXISTS uq_history_event
          ON play_history(sha1, played_at, fully_played);

        CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);

        -- per-track / per-album / per-artist playback gain, in decibels
        -- (0 = unchanged, positive = boost). `key` is the server-assembled
        -- canonical identity for the scope (see volumeKey); the descriptive
        -- sha1/artist/album columns are kept so the set can be listed back to
        -- clients. Applied by the audio player when a track starts, with
        -- precedence track > album > artist (see effectiveGainDecibels).
        CREATE TABLE IF NOT EXISTS volume_adjustment (
          scope TEXT NOT NULL CHECK (scope IN ('track','album','artist')),
          key   TEXT NOT NULL,
          sha1  TEXT, artist TEXT, album TEXT,
          decibels REAL NOT NULL, updated_at REAL NOT NULL,
          PRIMARY KEY (scope, key));

        -- one row per device that has completed pairing. We store only the SHA256
        -- hash of the device's bearer token, never the token itself, so a leaked
        -- database can't be replayed against the server.
        CREATE TABLE IF NOT EXISTS paired_clients (
          id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL,
          token_hash TEXT NOT NULL UNIQUE, created_at REAL NOT NULL, last_seen REAL NOT NULL);

        -- the APNs push token of each running Live Activity, so the server can
        -- update the lock screen while the app is suspended. One row per activity.
        CREATE TABLE IF NOT EXISTS live_activity_tokens (
          activity_id TEXT PRIMARY KEY, device_id TEXT NOT NULL,
          token TEXT NOT NULL, updated_at REAL NOT NULL);
        """)
    }

    /// Renames columns left over from before the Credit/Artist rename (formerly
    /// Artist/Band). Idempotent and safe to run on every launch: a fresh
    /// `CREATE TABLE` already has the new names, so `columnNamesOnQueue` simply
    /// won't find the old ones to rename.
    private func migrateLegacyColumnNamesOnQueue() throws {
        var tracksColumns = try columnNamesOnQueue(ofTable: "tracks")
        if tracksColumns.contains("artist") && !tracksColumns.contains("credit") {
            try execOnQueue("ALTER TABLE tracks RENAME COLUMN artist TO credit;")
            tracksColumns = try columnNamesOnQueue(ofTable: "tracks")
        }
        if tracksColumns.contains("band") && !tracksColumns.contains("artist") {
            try execOnQueue("ALTER TABLE tracks RENAME COLUMN band TO artist;")
        }

        let volumeColumns = try columnNamesOnQueue(ofTable: "volume_adjustment")
        if volumeColumns.contains("band") && !volumeColumns.contains("artist") {
            try execOnQueue("ALTER TABLE volume_adjustment RENAME COLUMN band TO artist;")
        }
    }

    private func columnNamesOnQueue(ofTable table: String) throws -> Set<String> {
        // table is a fixed internal identifier, never user input.
        var names = Set<String>()
        let stmt = try prepareOnQueue("PRAGMA table_info(\(table));")
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = columnText(stmt, 1) { names.insert(name) }
        }
        return names
    }

    // MARK: - paired clients

    /// Records a newly paired device. `tokenHash` is the SHA256 hex of the bearer
    /// token handed to the device; the raw token is never persisted.
    public func addPairedClient(name: String, tokenHash: String, at time: Double) throws {
        try queue.sync {
            try execOnQueue("""
              INSERT INTO paired_clients (name, token_hash, created_at, last_seen)
              VALUES (?,?,?,?)
              ON CONFLICT(token_hash) DO UPDATE SET name=excluded.name, last_seen=excluded.last_seen;
              """, text: [name, tokenHash], doubles: [time, time])
        }
    }

    /// The set of valid token hashes, loaded into RAM at startup so the per-request
    /// auth check never has to touch the database.
    public func loadPairedTokenHashes() throws -> Set<String> {
        try queue.sync {
            var hashes = Set<String>()
            let stmt = try prepareOnQueue("SELECT token_hash FROM paired_clients;")
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let hash = columnText(stmt, 0) { hashes.insert(hash) }
            }
            return hashes
        }
    }

    public struct PairedClientRow: Equatable, Sendable {
        public let id: Int
        public let name: String
        public let tokenHash: String
        public let createdAt: Double
        public let lastSeen: Double
    }

    /// Every paired device, oldest first.
    public func pairedClients() throws -> [PairedClientRow] {
        try queue.sync {
            var rows: [PairedClientRow] = []
            let stmt = try prepareOnQueue("""
              SELECT id, name, token_hash, created_at, last_seen FROM paired_clients
              ORDER BY created_at, id;
              """)
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                rows.append(PairedClientRow(id: Int(sqlite3_column_int64(stmt, 0)),
                                            name: columnText(stmt, 1) ?? "",
                                            tokenHash: columnText(stmt, 2) ?? "",
                                            createdAt: sqlite3_column_double(stmt, 3),
                                            lastSeen: sqlite3_column_double(stmt, 4)))
            }
            return rows
        }
    }

    /// Forgets a paired device, along with the push tokens it registered (a
    /// removed device must stop receiving what is playing).
    public func deletePairedClient(tokenHash: String) throws {
        try queue.sync {
            try execOnQueue("DELETE FROM live_activity_tokens WHERE device_id = ?;",
                            text: [tokenHash])
            try execOnQueue("DELETE FROM paired_clients WHERE token_hash = ?;",
                            text: [tokenHash])
        }
    }

    /// Records that a device was just heard from. Asynchronous: it is called
    /// from the auth check, which must not wait for the disk.
    public func touchPairedClient(tokenHash: String, at time: Double) {
        queue.async { [self] in
            do {
                // numbered parameters: text is bound first, then the double
                try execOnQueue("UPDATE paired_clients SET last_seen = ?2 WHERE token_hash = ?1;",
                                text: [tokenHash], doubles: [time])
            } catch {
                Log.w("could not update last_seen: \(error)")
            }
        }
    }

    // MARK: - live activity tokens

    public struct LiveActivityTokenRow: Equatable, Sendable {
        public let deviceId: String
        public let activityId: String
        public let token: String
        public let updatedAt: Double
    }

    /// Stores (or replaces) the push token of one activity.
    public func upsertLiveActivityToken(deviceId: String, activityId: String,
                                        token: String, at time: Double) throws {
        try queue.sync {
            try execOnQueue("""
              INSERT INTO live_activity_tokens (activity_id, device_id, token, updated_at)
              VALUES (?,?,?,?)
              ON CONFLICT(activity_id) DO UPDATE SET device_id=excluded.device_id,
                token=excluded.token, updated_at=excluded.updated_at;
              """, text: [activityId, deviceId, token], doubles: [time])
        }
    }

    public func deleteLiveActivityToken(activityId: String) throws {
        try queue.sync {
            try execOnQueue("DELETE FROM live_activity_tokens WHERE activity_id = ?;",
                            text: [activityId])
        }
    }

    public func deleteLiveActivityTokens(token: String) throws {
        try queue.sync {
            try execOnQueue("DELETE FROM live_activity_tokens WHERE token = ?;", text: [token])
        }
    }

    public func liveActivityTokens() throws -> [LiveActivityTokenRow] {
        try queue.sync {
            var rows: [LiveActivityTokenRow] = []
            let stmt = try prepareOnQueue("""
              SELECT device_id, activity_id, token, updated_at
              FROM live_activity_tokens ORDER BY activity_id;
              """)
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                rows.append(LiveActivityTokenRow(
                    deviceId: columnText(stmt, 0) ?? "", activityId: columnText(stmt, 1) ?? "",
                    token: columnText(stmt, 2) ?? "", updatedAt: sqlite3_column_double(stmt, 3)))
            }
            return rows
        }
    }

    // MARK: - history: write

    @discardableResult
    public func recordPlay(of sha1: String, at time: Double) throws -> Bool {
        try recordEvent(sha1: sha1, time: time, fullyPlayed: true)
    }

    @discardableResult
    public func recordSkip(of sha1: String, at time: Double) throws -> Bool {
        try recordEvent(sha1: sha1, time: time, fullyPlayed: false)
    }

    /// Returns false when the event was already stored.
    private func recordEvent(sha1: String, time: Double, fullyPlayed: Bool) throws -> Bool {
        try queue.sync {
            let stmt = try prepareOnQueue(
              "INSERT OR IGNORE INTO play_history (sha1, played_at, fully_played) VALUES (?,?,?);")
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, sha1)
            sqlite3_bind_double(stmt, 2, time)
            sqlite3_bind_int(stmt, 3, fullyPlayed ? 1 : 0)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw JukeboxDatabaseError.step(String(cString: sqlite3_errmsg(db)))
            }
            return sqlite3_changes(db) > 0
        }
    }

    // MARK: - history: read

    /// Loads the full event log into the dictionary shape the in-RAM `History`
    /// and the `/history` API use. Every event is retained.
    public func loadHistory() throws -> (plays: [String: [Double]], skips: [String: [Double]]) {
        try queue.sync {
            var plays: [String: [Double]] = [:]
            var skips: [String: [Double]] = [:]
            let stmt = try prepareOnQueue(
              "SELECT sha1, played_at, fully_played FROM play_history ORDER BY played_at;")
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let sha1 = columnText(stmt, 0) else { continue }
                let time = sqlite3_column_double(stmt, 1)
                if sqlite3_column_int(stmt, 2) == 1 {
                    plays[sha1, default: []].append(time)
                } else {
                    skips[sha1, default: []].append(time)
                }
            }
            return (plays, skips)
        }
    }

    // MARK: - history: one-time legacy import

    public func isLegacyHistoryImported() -> Bool {
        return (try? metaValue(forKey: "legacy_history_imported")) == "1"
    }

    /// Imports legacy `.txt` history events and marks the import done, atomically
    /// in a single transaction so a crash can never leave a half-import that
    /// re-runs. `INSERT OR IGNORE` + the unique event index make it idempotent
    /// even if called twice. Safe to call with an empty array (just sets the
    /// marker so we never rescan the legacy files again).
    public func importLegacyHistory(_ events: [(sha1: String, time: Double, fullyPlayed: Bool)]) throws {
        try queue.sync {
            try execOnQueue("BEGIN IMMEDIATE;")
            do {
                if !events.isEmpty {
                    let stmt = try prepareOnQueue(
                      "INSERT OR IGNORE INTO play_history (sha1, played_at, fully_played) VALUES (?,?,?);")
                    defer { sqlite3_finalize(stmt) }
                    for event in events {
                        sqlite3_reset(stmt)
                        sqlite3_clear_bindings(stmt)
                        bind(stmt, 1, event.sha1)
                        sqlite3_bind_double(stmt, 2, event.time)
                        sqlite3_bind_int(stmt, 3, event.fullyPlayed ? 1 : 0)
                        guard sqlite3_step(stmt) == SQLITE_DONE else {
                            throw JukeboxDatabaseError.step(String(cString: sqlite3_errmsg(db)))
                        }
                    }
                }
                try setMetaOnQueue(key: "legacy_history_imported", value: "1")
                try setMetaOnQueue(key: "legacy_history_imported_count", value: "\(events.count)")
                try execOnQueue("COMMIT;")
            } catch {
                try? execOnQueue("ROLLBACK;")
                throw error
            }
        }
        Log.i("imported \(events.count) legacy history events")
    }

    // MARK: - track catalog reconciliation

    /// Raise this when the parser starts keeping something it used to drop, so
    /// that the next `reconcile` re-reads unchanged sidecars whose stored row is
    /// missing it (a NULL `duration`).
    private static let sidecarParserVersion = 1
    private static let sidecarParserVersionKey = "sidecar_parser_version"

    /// Fills `trackFinder` with the catalog as last stored, without looking at
    /// the disk, so it can be served while `reconcile` runs.
    public func loadStoredCatalog(into trackFinder: TrackFinder) throws {
        trackFinder.tracks = try storedCatalog().mapValues { ($0.track, sortedByPath($0.urls)) }
    }

    /// Walks `musicDir`, reconciles what is on disk against the DB (incremental:
    /// JSON is only re-parsed when a sidecar is new or its modification time
    /// changed, or once after a parser upgrade; an audio file with no sidecar is
    /// only read and hashed when it is new or changed, and those are saved and
    /// published in batches), and rebuilds `trackFinder.tracks` to reflect what
    /// is currently available on disk. Tracks/files no longer present are flagged
    /// `available = 0` rather than deleted, so history keeps resolving them.
    /// After a disk error nothing is flagged: what was not seen may still be there.
    public func reconcile(musicDir: String, into trackFinder: TrackFinder) {
        catalogLock.lock(); defer { catalogLock.unlock() }
        let scanStart = Date().timeIntervalSince1970
        let musicURL = URL(fileURLWithPath: musicDir, isDirectory: true)

        // 1. existing state from the DB
        var existingFiles = (try? loadTrackFiles()) ?? [:]      // json_path -> row
        let existingMeta = (try? loadTrackMetadata()) ?? [:]    // sha1 -> AudioTrack

        let parsedBy = (try? metaValue(forKey: Self.sidecarParserVersionKey)).flatMap { Int($0) } ?? 0
        let reparseMissingDurations = parsedBy < Self.sidecarParserVersion

        // 2. walk the tree (filesystem only — no DB I/O here)
        var seen = Set<String>()                                 // json_paths found this scan
        var audioFiles = [URL]()
        var claimed = Set<FileIdentity>()                        // audio a sidecar speaks for
        var reactivate = [String]()                              // were available=0, now present
        var changed = [ScannedFile]()                            // need upsert
        var resultMeta: [String: AudioTrack] = [:]
        var resultPaths: [String: [URL]] = [:]
        var diskErrors = 0

        let walked = walk(musicURL, onError: { url, error in
            Log.e("could not scan \(url.path): \(error)")
            diskErrors += 1
        }, audio: { audioFiles.append($0) }, sidecar: { url, mtime in
            let jsonPath = url.path
            if let row = existingFiles[jsonPath],
               abs(row.mtime - mtime) < 0.001,
               let track = existingMeta[row.sha1],
               !(reparseMissingDurations && track.Duration == nil),
               staysInDirectory(track.Filename),
               FileManager.default.fileExists(atPath: row.audioPath)
            {
                // unchanged sidecar with a reachable audio file: reuse stored
                // metadata, skip the (expensive) JSON parse.
                seen.insert(jsonPath)
                if let status = fileStatus(row.audioPath) { claimed.insert(status.identity) }
                if !row.available { reactivate.append(jsonPath) }
                resultMeta[row.sha1] = track
                resultPaths[row.sha1, default: []].append(URL(fileURLWithPath: row.audioPath))
                return
            }

            // new or changed sidecar: parse it.
            do {
                let file = try scanSidecar(url, mtime: mtime)
                seen.insert(jsonPath)
                if let status = fileStatus(file.audioPath) { claimed.insert(status.identity) }
                changed.append(file)
                resultMeta[file.track.SHA1] = file.track
                resultPaths[file.track.SHA1, default: []].append(URL(fileURLWithPath: file.audioPath))
            } catch let error as MissingAudioFile {
                Log.d("\(jsonPath): \(error)")
            } catch let error as EscapingFilename {
                Log.e("\(jsonPath): \(error)")
            } catch let error as DecodingError {
                Log.e("could not decode track json \(jsonPath): \(error)")
            } catch CocoaError.fileReadNoSuchFile {
                Log.d("sidecar is gone: \(jsonPath)")
            } catch {
                Log.e("could not read track json \(jsonPath): \(error)")
                diskErrors += 1
                // what it said before still stands
                if let row = existingFiles[jsonPath], let status = fileStatus(row.audioPath) {
                    claimed.insert(status.identity)
                }
            }
        })
        guard walked else {
            Log.e("could not enumerate music dir \(musicDir)")
            return
        }

        // audio that no sidecar speaks for is read directly
        var unread = [(url: URL, mtime: Double)]()
        for url in audioFiles.sorted(by: { $0.path < $1.path }) {
            guard let status = fileStatus(url.path) else {
                if errno != ENOENT {
                    Log.e("could not look at \(url.path): \(String(cString: strerror(errno)))")
                    diskErrors += 1
                }
                continue
            }
            guard status.isRegular, !claimed.contains(status.identity) else { continue }
            let path = url.path
            if let row = existingFiles[path],
               abs(row.mtime - status.mtime) < 0.001,
               let track = existingMeta[row.sha1]
            {
                seen.insert(path)
                if !row.available { reactivate.append(path) }
                if resultMeta[row.sha1] == nil { resultMeta[row.sha1] = track }
                resultPaths[row.sha1, default: []].append(URL(fileURLWithPath: path))
            } else {
                unread.append((url, status.mtime))
            }
        }

        // a sidecar that has appeared replaces what was read from its file
        let superseded = directRows(in: existingFiles, claimedBy: claimed)
        for path in superseded.keys { existingFiles[path] = nil }

        // 3. persist what the sidecars changed, in one transaction
        do {
            try save(changed, reactivating: reactivate, removing: superseded,
                     previous: existingFiles, into: trackFinder, now: scanStart)
        } catch {
            Log.e("reconcile transaction failed: \(error)")
        }

        // then the files without one, a batch at a time, after publishing what
        // is already known
        var readCount = 0
        if !unread.isEmpty {
            trackFinder.merge(resultMeta.flatMap { sha1, track in
                (resultPaths[sha1] ?? []).map { (track: track as AudioTrackType, url: $0) }
            })
        }
        for first in stride(from: 0, to: unread.count, by: max(1, directBatchSize)) {
            var batch = [ScannedFile]()
            for (url, mtime) in unread[first..<min(first + max(1, directBatchSize), unread.count)] {
                do {
                    batch.append(try scanAudioFile(url, mtime: mtime, musicURL: musicURL))
                    seen.insert(url.path)
                } catch let error as AudioFileTags.NotPlayable {
                    Log.w("skipping \(url.path): \(error)")
                } catch CocoaError.fileReadNoSuchFile {
                    Log.d("audio file is gone: \(url.path)")
                } catch {
                    Log.e("could not read \(url.path): \(error)")
                    diskErrors += 1
                }
            }
            var listed = batch.map { (track: $0.track, url: URL(fileURLWithPath: $0.audioPath)) }
            do {
                listed = try save(batch, previous: existingFiles, into: trackFinder, now: scanStart)
            } catch {
                Log.e("could not save scanned files: \(error)")
            }
            for (track, url) in listed {
                resultMeta[track.SHA1] = track
                resultPaths[track.SHA1, default: []].append(url)
            }
            trackFinder.merge(listed.map { (track: $0.track as AudioTrackType, url: $0.url) })
            readCount += batch.count
            afterDirectBatch?()
        }

        queue.sync {
            do {
                try execOnQueue("BEGIN IMMEDIATE;")
                // guard: never mass-flip availability when the scan came up empty
                // (e.g. an unmounted music volume) or could not see everything.
                if diskErrors > 0 {
                    Log.w("reconcile hit \(diskErrors) disk error(s) — skipping the unavailable sweep")
                } else if seen.isEmpty && !existingFiles.isEmpty {
                    Log.w("reconcile found no tracks on disk but DB has \(existingFiles.count) — skipping the unavailable sweep")
                } else {
                    for (jsonPath, _) in existingFiles where !seen.contains(jsonPath) {
                        try execOnQueue("UPDATE track_files SET available=0 WHERE json_path=?;",
                                        text: [jsonPath])
                    }
                    try execOnQueue("UPDATE tracks SET available=0 WHERE sha1 NOT IN (SELECT DISTINCT sha1 FROM track_files WHERE available=1);")
                    try execOnQueue("UPDATE tracks SET available=1 WHERE sha1 IN (SELECT DISTINCT sha1 FROM track_files WHERE available=1);")
                    // only a scan that saw the whole library has repaired it
                    try setMetaOnQueue(key: Self.sidecarParserVersionKey,
                                       value: "\(Self.sidecarParserVersion)")
                }
                try execOnQueue("COMMIT;")
            } catch {
                Log.e("reconcile transaction failed: \(error)")
                try? execOnQueue("ROLLBACK;")
            }
        }

        // 4. rebuild the in-RAM catalog from what is available on disk now.
        // Sort paths so track(forHash:)'s urls[0] is stable across restarts.
        var tracks: [String: (AudioTrackType, [URL])] = [:]
        // after a disk error, keep what is stored but was not seen
        if diskErrors > 0 {
            do {
                for (sha1, stored) in try storedCatalog() {
                    tracks[sha1] = (stored.track, sortedByPath(stored.urls))
                }
            } catch {
                Log.e("could not load the stored catalog: \(error)")
            }
        }
        for (sha1, track) in resultMeta {
            let urls = Set(resultPaths[sha1] ?? []).union(tracks[sha1]?.1 ?? [])
            tracks[sha1] = (track, sortedByPath(Array(urls)))
        }
        trackFinder.tracks = tracks
        Log.i("reconcile: \(tracks.count) available tracks (\(changed.count) parsed, \(readCount) read from audio files, \(seen.count - changed.count - readCount) reused)")
    }

    /// Ingests a single directory at runtime (the `/discover` route): upserts
    /// what it finds and merges it into `trackFinder`, without the
    /// mark-unavailable sweep that a full reconcile performs. Throws when the
    /// directory is not `musicDir` or below it, cannot be walked, or the
    /// database write fails; files that could not be ingested are listed in the
    /// report.
    public func ingest(directory: String, musicDir: String,
                       into trackFinder: TrackFinder) throws -> IngestReport
    {
        let dirURL = try confined(directory, to: musicDir)

        catalogLock.lock(); defer { catalogLock.unlock() }
        let now = Date().timeIntervalSince1970
        let musicURL = URL(fileURLWithPath: musicDir, isDirectory: true)
        let existingFiles = try loadTrackFiles()
        let existingMeta = try loadTrackMetadata()
        var found = [ScannedFile]()
        var audioFiles = [URL]()
        var failures = [String]()
        let walked = walk(dirURL, onError: { url, error in
            failures.append("\(url.path): \(error.localizedDescription)")
        }, audio: { audioFiles.append($0) }, sidecar: { url, mtime in
            do {
                found.append(try scanSidecar(url, mtime: mtime))
            } catch {
                failures.append("\(url.path): \(error)")
            }
        })
        guard walked else { throw JukeboxDatabaseError.notADirectory(directory) }

        // also what a stored sidecar outside this directory speaks for
        var claimed = Set(found.compactMap { fileStatus($0.audioPath)?.identity })
        let directoryPrefix = dirURL.path + "/"
        for (jsonPath, row) in existingFiles
          where jsonPath != row.audioPath && row.audioPath.hasPrefix(directoryPrefix)
              && FileManager.default.fileExists(atPath: jsonPath)
        {
            if let status = fileStatus(row.audioPath) { claimed.insert(status.identity) }
        }

        var listed = try save(found, removing: directRows(in: existingFiles, claimedBy: claimed),
                              previous: existingFiles, into: trackFinder, now: now)
        trackFinder.merge(listed.map { (track: $0.track as AudioTrackType, url: $0.url) })
        var ingested = listed.count

        var batch = [ScannedFile]()
        func saveBatch() throws {
            listed = try save(batch, previous: existingFiles, into: trackFinder, now: now)
            trackFinder.merge(listed.map { (track: $0.track as AudioTrackType, url: $0.url) })
            ingested += listed.count
            batch = []
        }
        for url in audioFiles.sorted(by: { $0.path < $1.path }) {
            guard let status = fileStatus(url.path), status.isRegular,
                  !claimed.contains(status.identity) else { continue }
            do {
                if let row = existingFiles[url.path],
                   abs(row.mtime - status.mtime) < 0.001,
                   let track = existingMeta[row.sha1]
                {
                    batch.append(ScannedFile(track: track, jsonPath: url.path,
                                             jsonMtime: row.mtime, audioPath: url.path))
                } else {
                    batch.append(try scanAudioFile(url, mtime: status.mtime, musicURL: musicURL))
                }
            } catch {
                failures.append("\(url.path): \(error)")
            }
            if batch.count >= directBatchSize { try saveBatch() }
        }
        try saveBatch()

        for failure in failures { Log.e("ingest failed for \(failure)") }
        Log.i("ingest: \(ingested) tracks from \(directory), \(failures.count) failures")
        return IngestReport(ingested: ingested, failures: failures)
    }

    /// The stored rows read straight from an audio file that a sidecar now
    /// speaks for, as path -> sha1.
    private func directRows(in files: [String: FileRow],
                            claimedBy claimed: Set<FileIdentity>) -> [String: String]
    {
        var rows: [String: String] = [:]
        for (path, row) in files where path == row.audioPath {
            if let status = fileStatus(path), claimed.contains(status.identity) {
                rows[path] = row.sha1
            }
        }
        return rows
    }

    /// Writes the files in one transaction, and takes out of `trackFinder` the
    /// entries they replace: the `removing` rows, and a path whose content now
    /// has another hash than in `previous`. Returns each file as the catalog
    /// now lists it.
    @discardableResult
    private func save(_ files: [ScannedFile], reactivating: [String] = [],
                      removing: [String: String] = [:], previous: [String: FileRow],
                      into trackFinder: TrackFinder, now: Double) throws
      -> [(track: AudioTrack, url: URL)]
    {
        var replaced = removing.map { (sha1: $0.value, path: $0.key) }
        for file in files {
            if let row = previous[file.jsonPath], row.sha1 != file.track.SHA1 {
                replaced.append((row.sha1, row.audioPath))
            }
        }
        let listed = try queue.sync {
            try execOnQueue("BEGIN IMMEDIATE;")
            do {
                for path in removing.keys {
                    try execOnQueue("DELETE FROM track_files WHERE json_path=?;", text: [path])
                }
                for file in files { try upsertTrackOnQueue(file, now: now) }
                for path in reactivating {
                    try execOnQueue("UPDATE track_files SET available=1 WHERE json_path=?;",
                                    text: [path])
                }
                for (sha1, _) in replaced {
                    try execOnQueue("""
                      UPDATE tracks SET available=0 WHERE sha1=?1 AND NOT EXISTS
                        (SELECT 1 FROM track_files WHERE sha1=?1 AND available=1);
                      """, text: [sha1])
                }
                let listed = try files.map { file in
                    (track: try trackOnQueue(file.track.SHA1) ?? file.track,
                     url: URL(fileURLWithPath: file.audioPath))
                }
                try execOnQueue("COMMIT;")
                return listed
            } catch {
                try? execOnQueue("ROLLBACK;")
                throw error
            }
        }
        for (sha1, path) in replaced {
            trackFinder.remove(URL(fileURLWithPath: path), fromHash: sha1)
        }
        return listed
    }

    /// The URL to walk for `directory`, once it is known to be `musicDir` or
    /// below it. It is spelled from `musicDir`, as `reconcile` spells it, so
    /// that one sidecar is never stored under two paths.
    private func confined(_ directory: String, to musicDir: String) throws -> URL {
        var isDirectory: ObjCBool = false
        guard let resolved = resolvedPath(directory),
              FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { throw JukeboxDatabaseError.notADirectory(directory) }

        let musicURL = URL(fileURLWithPath: musicDir, isDirectory: true)
        guard let root = resolvedPath(musicDir) else {
            throw JukeboxDatabaseError.outsideMusicDirectory(directory)
        }
        if resolved == root { return musicURL }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard resolved.hasPrefix(prefix) else {
            throw JukeboxDatabaseError.outsideMusicDirectory(directory)
        }
        return musicURL.appendingPathComponent(String(resolved.dropFirst(prefix.count)),
                                               isDirectory: true)
    }

    // MARK: - files

    /// Calls `sidecar` with every *.json file under `directory` and its
    /// modification time, `audio` with every file that may hold music, and
    /// `onError` with whatever could not be walked. Hidden files are skipped.
    /// False when the walk could not be started at all.
    private func walk(_ directory: URL,
                      onError: @escaping (URL, Error) -> Void,
                      audio: (URL) -> Void,
                      sidecar: (URL, Double) -> Void) -> Bool
    {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(
                at: directory, includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles],
                errorHandler: { url, error in
                    onError(url, error)
                    return true   // carry on with the rest of the tree
                })
        else { return false }

        for case let url as URL in enumerator {
            if url.pathExtension == "json" {
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                  .contentModificationDate?.timeIntervalSince1970 ?? 0
                sidecar(url, mtime)
            } else if AudioFileTags.isAudioFile(url) {
                audio(url)
            }
        }
        return true
    }

    private func scanAudioFile(_ url: URL, mtime: Double, musicURL: URL) throws -> ScannedFile {
        let track = try AudioFileTags.track(at: url, folders: folders(of: url, below: musicURL))
        return ScannedFile(track: track, jsonPath: url.path,
                           jsonMtime: mtime, audioPath: url.path)
    }

    private func scanSidecar(_ url: URL, mtime: Double) throws -> ScannedFile {
        let track = try JSONDecoder().decode(AudioTrack.self, from: Data(contentsOf: url)).sanitized
        guard staysInDirectory(track.Filename) else {
            throw EscapingFilename(filename: track.Filename)
        }
        let audioURL = url.deletingLastPathComponent()
          .appendingPathComponent(track.Filename, isDirectory: false)
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            throw MissingAudioFile(path: audioURL.path)
        }
        return ScannedFile(track: track, jsonPath: url.path,
                           jsonMtime: mtime, audioPath: audioURL.path)
    }

    private func sortedByPath(_ urls: [URL]) -> [URL] {
        urls.sorted { $0.path < $1.path }
    }

    /// Every track the database holds as available, with its available files.
    private func storedCatalog() throws -> [String: (track: AudioTrack, urls: [URL])] {
        let files = try loadTrackFiles()
        let metadata = try loadTrackMetadata()
        var catalog: [String: (track: AudioTrack, urls: [URL])] = [:]
        for row in files.values where row.available {
            guard let track = metadata[row.sha1] else { continue }
            catalog[row.sha1, default: (track, [])].urls.append(URL(fileURLWithPath: row.audioPath))
        }
        return catalog
    }

    // MARK: - catalog reads (on queue)

    private struct FileRow { let mtime: Double; let sha1: String; let audioPath: String; let available: Bool }

    private func loadTrackFiles() throws -> [String: FileRow] {
        try queue.sync {
            var map: [String: FileRow] = [:]
            let stmt = try prepareOnQueue(
              "SELECT json_path, json_mtime, sha1, audio_path, available FROM track_files;")
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let jsonPath = columnText(stmt, 0),
                      let sha1 = columnText(stmt, 2),
                      let audioPath = columnText(stmt, 3) else { continue }
                map[jsonPath] = FileRow(mtime: sqlite3_column_double(stmt, 1),
                                        sha1: sha1, audioPath: audioPath,
                                        available: sqlite3_column_int(stmt, 4) == 1)
            }
            return map
        }
    }

    private static let selectTracks = """
      SELECT sha1, credit, artist, album, conductor, title, filename, duration,
             audio_bitrate, sample_rate, track_number, genre, year, original_date
      FROM tracks
      """

    private func loadTrackMetadata() throws -> [String: AudioTrack] {
        try queue.sync {
            var map: [String: AudioTrack] = [:]
            let stmt = try prepareOnQueue(Self.selectTracks + ";")
            defer { sqlite3_finalize(stmt) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let track = track(from: stmt) { map[track.SHA1] = track }
            }
            return map
        }
    }

    private func trackOnQueue(_ sha1: String) throws -> AudioTrack? {
        let stmt = try prepareOnQueue(Self.selectTracks + " WHERE sha1=?;")
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, sha1)
        return sqlite3_step(stmt) == SQLITE_ROW ? track(from: stmt) : nil
    }

    private func track(from stmt: OpaquePointer?) -> AudioTrack? {
        guard let sha1 = columnText(stmt, 0),
              let credit = columnText(stmt, 1),
              let artist = columnText(stmt, 2),
              let title = columnText(stmt, 5),
              let filename = columnText(stmt, 6) else { return nil }
        return AudioTrack(
          Credit: credit, Artist: artist, Album: columnText(stmt, 3),
          Conductor: columnText(stmt, 4), Title: title, Filename: filename,
          SHA1: sha1, Duration: columnText(stmt, 7),
          AudioBitrate: columnText(stmt, 8), SampleRate: columnText(stmt, 9),
          TrackNumber: columnText(stmt, 10), Genre: columnText(stmt, 11),
          Year: columnText(stmt, 12), OriginalDate: columnText(stmt, 13))
    }

    /// Whether another available file than the one at `jsonPath` has this hash.
    private func hasOtherFileOnQueue(sha1: String, than jsonPath: String) throws -> Bool {
        let stmt = try prepareOnQueue(
          "SELECT 1 FROM track_files WHERE sha1=? AND json_path<>? AND available=1;")
        defer { sqlite3_finalize(stmt) }
        bind(stmt, 1, sha1)
        bind(stmt, 2, jsonPath)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    // MARK: - catalog writes (assume already on queue)

    private func upsertTrackOnQueue(_ file: ScannedFile, now: Double) throws {
        // a file read directly never overrides what a sidecar, or an earlier
        // copy of the same content, says about the track
        if try !(file.isDirect && hasOtherFileOnQueue(sha1: file.track.SHA1,
                                                      than: file.jsonPath)) {
            try upsertMetadataOnQueue(file.track, now: now)
        }
        try upsertFileOnQueue(file, now: now)
    }

    private func upsertMetadataOnQueue(_ t: AudioTrack, now: Double) throws {
        let trackStmt = try prepareOnQueue("""
          INSERT INTO tracks
            (sha1, credit, artist, album, conductor, title, filename, duration,
             audio_bitrate, sample_rate, track_number, genre, year, original_date,
             available, first_seen, last_seen)
          VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,1,?,?)
          ON CONFLICT(sha1) DO UPDATE SET
            credit=excluded.credit, artist=excluded.artist, album=excluded.album,
            conductor=excluded.conductor, title=excluded.title, filename=excluded.filename,
            duration=excluded.duration, audio_bitrate=excluded.audio_bitrate,
            sample_rate=excluded.sample_rate, track_number=excluded.track_number,
            genre=excluded.genre, year=excluded.year, original_date=excluded.original_date,
            available=1, last_seen=excluded.last_seen;
          """)
        defer { sqlite3_finalize(trackStmt) }
        bind(trackStmt, 1, t.SHA1)
        bind(trackStmt, 2, t.Credit)
        bind(trackStmt, 3, t.Artist)
        bind(trackStmt, 4, t.Album)
        bind(trackStmt, 5, t.Conductor)
        bind(trackStmt, 6, t.Title)
        bind(trackStmt, 7, t.Filename)
        bind(trackStmt, 8, t.Duration)
        bind(trackStmt, 9, t.AudioBitrate)
        bind(trackStmt, 10, t.SampleRate)
        bind(trackStmt, 11, t.TrackNumber)
        bind(trackStmt, 12, t.Genre)
        bind(trackStmt, 13, t.Year)
        bind(trackStmt, 14, t.OriginalDate)
        sqlite3_bind_double(trackStmt, 15, now)
        sqlite3_bind_double(trackStmt, 16, now)
        guard sqlite3_step(trackStmt) == SQLITE_DONE else {
            throw JukeboxDatabaseError.step(String(cString: sqlite3_errmsg(db)))
        }

    }

    private func upsertFileOnQueue(_ file: ScannedFile, now: Double) throws {
        let fileStmt = try prepareOnQueue("""
          INSERT INTO track_files (sha1, json_path, json_mtime, audio_path, available, first_seen, last_seen)
          VALUES (?,?,?,?,1,?,?)
          ON CONFLICT(json_path) DO UPDATE SET
            sha1=excluded.sha1, json_mtime=excluded.json_mtime,
            audio_path=excluded.audio_path, available=1, last_seen=excluded.last_seen;
          """)
        defer { sqlite3_finalize(fileStmt) }
        bind(fileStmt, 1, file.track.SHA1)
        bind(fileStmt, 2, file.jsonPath)
        sqlite3_bind_double(fileStmt, 3, file.jsonMtime)
        bind(fileStmt, 4, file.audioPath)
        sqlite3_bind_double(fileStmt, 5, now)
        sqlite3_bind_double(fileStmt, 6, now)
        guard sqlite3_step(fileStmt) == SQLITE_DONE else {
            throw JukeboxDatabaseError.step(String(cString: sqlite3_errmsg(db)))
        }
    }

    // MARK: - meta

    private func metaValue(forKey key: String) throws -> String? {
        try queue.sync {
            let stmt = try prepareOnQueue("SELECT value FROM meta WHERE key=?;")
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, key)
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: return columnText(stmt, 0)
            case SQLITE_DONE: return nil
            default: throw JukeboxDatabaseError.step(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private func setMetaOnQueue(key: String, value: String) throws {
        try execOnQueue("INSERT OR REPLACE INTO meta (key, value) VALUES (?,?);",
                        text: [key, value])
    }

    public func count(ofTable table: String) -> Int {
        // table is a fixed internal identifier, never user input.
        (try? queue.sync {
            let stmt = try prepareOnQueue("SELECT COUNT(*) FROM \(table);")
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }) ?? 0
    }

    // MARK: - volume adjustments

    // Separates artist from album in an album-scope key. A control character
    // that cannot occur in a tag value, so it can never collide with real
    // metadata.
    private static let volumeKeySeparator = "\u{1f}"

    /// The canonical storage key for a scope. Throws if the fields required by
    /// the scope are missing (so a malformed request can't create a junk row).
    private func volumeKey(scope: String, sha1: String?, artist: String?, album: String?) throws -> String {
        switch VolumeScope(rawValue: scope) {
        case .track:
            guard let sha1, !sha1.isEmpty else {
                throw JukeboxDatabaseError.invalidScope("track volume adjustment requires a sha1")
            }
            return sha1
        case .album:
            guard let artist, !artist.isEmpty, let album = album, !album.isEmpty else {
                throw JukeboxDatabaseError.invalidScope("album volume adjustment requires artist and album")
            }
            return artist + Self.volumeKeySeparator + album
        case .artist:
            guard let artist, !artist.isEmpty else {
                throw JukeboxDatabaseError.invalidScope("artist volume adjustment requires an artist")
            }
            return artist
        case nil:
            throw JukeboxDatabaseError.invalidScope("unknown volume scope \(scope)")
        }
    }

    /// Upserts a volume adjustment for a scope. `decibels` is stored as given;
    /// callers (the API) are expected to clamp to a sane range first.
    public func setVolumeAdjustment(scope: String, sha1: String?, artist: String?,
                                    album: String?, decibels: Double, at time: Double) throws {
        let key = try volumeKey(scope: scope, sha1: sha1, artist: artist, album: album)
        try queue.sync {
            let stmt = try prepareOnQueue("""
              INSERT INTO volume_adjustment (scope, key, sha1, artist, album, decibels, updated_at)
              VALUES (?,?,?,?,?,?,?)
              ON CONFLICT(scope,key) DO UPDATE SET
                sha1=excluded.sha1, artist=excluded.artist, album=excluded.album,
                decibels=excluded.decibels, updated_at=excluded.updated_at;
              """)
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, scope)
            bind(stmt, 2, key)
            bind(stmt, 3, sha1)
            bind(stmt, 4, artist)
            bind(stmt, 5, album)
            sqlite3_bind_double(stmt, 6, decibels)
            sqlite3_bind_double(stmt, 7, time)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw JukeboxDatabaseError.step(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    /// Removes a stored adjustment (equivalent to resetting it to 0 dB).
    public func clearVolumeAdjustment(scope: String, sha1: String?,
                                      artist: String?, album: String?) throws {
        let key = try volumeKey(scope: scope, sha1: sha1, artist: artist, album: album)
        try queue.sync {
            try execOnQueue("DELETE FROM volume_adjustment WHERE scope=? AND key=?;",
                            text: [scope, key])
        }
    }

    /// The effective gain, in decibels, that should be applied when this track
    /// plays: the most specific adjustment wins (track > album > artist). Returns
    /// 0 (unity) when nothing matches or on any error, so playback never breaks.
    public func effectiveGainDecibels(forHash sha1: String) -> Double {
        (try? queue.sync {
            // resolve the track's artist/album so we can build the album/artist keys
            var artist: String?
            var album: String?
            let meta = try prepareOnQueue("SELECT artist, album FROM tracks WHERE sha1=?1;")
            defer { sqlite3_finalize(meta) }
            bind(meta, 1, sha1)
            if sqlite3_step(meta) == SQLITE_ROW {
                artist = columnText(meta, 0)
                album = columnText(meta, 1)
            }

            let albumKey: String? = (artist != nil && album != nil)
              ? artist! + Self.volumeKeySeparator + album! : nil
            let artistKey = artist

            // one query for all three candidate rows; a nil key binds NULL and
            // `key = NULL` never matches, so absent scopes are simply skipped
            let stmt = try prepareOnQueue("""
              SELECT scope, decibels FROM volume_adjustment
               WHERE (scope='track'  AND key=?1)
                  OR (scope='album'  AND key=?2)
                  OR (scope='artist' AND key=?3);
              """)
            defer { sqlite3_finalize(stmt) }
            bind(stmt, 1, sha1)
            bind(stmt, 2, albumKey)
            bind(stmt, 3, artistKey)

            var byScope: [String: Double] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let scope = columnText(stmt, 0) {
                    byScope[scope] = sqlite3_column_double(stmt, 1)
                }
            }
            return byScope["track"] ?? byScope["album"] ?? byScope["artist"] ?? 0.0
        }) ?? 0.0
    }

    /// Every stored adjustment, for listing back to clients.
    public func allVolumeAdjustments()
      throws -> [(scope: String, sha1: String?, artist: String?, album: String?, decibels: Double)] {
        try queue.sync {
            var ret: [(scope: String, sha1: String?, artist: String?, album: String?, decibels: Double)] = []
            let stmt = try prepareOnQueue(
              "SELECT scope, sha1, artist, album, decibels FROM volume_adjustment;")
            defer { sqlite3_finalize(stmt) }
            var status = sqlite3_step(stmt)
            while status == SQLITE_ROW {
                ret.append((scope: columnText(stmt, 0) ?? "",
                            sha1: columnText(stmt, 1),
                            artist: columnText(stmt, 2),
                            album: columnText(stmt, 3),
                            decibels: sqlite3_column_double(stmt, 4)))
                status = sqlite3_step(stmt)
            }
            // a failed step must not pass for the end of a shorter list
            guard status == SQLITE_DONE else {
                throw JukeboxDatabaseError.step(String(cString: sqlite3_errmsg(db)))
            }
            return ret
        }
    }

    // MARK: - master volume

    // The single global master gain, kept in the key/value `meta` table. It is a
    // REDUCTION from full volume (<= 0 dB, 0 = full) and is applied on top of the
    // per-track/album/artist adjustment (see VolumeAdjustmentProvider), so the two
    // compose additively.
    private static let masterGainMetaKey = "master_gain_db"

    /// The global master gain (dB). 0 (full volume) when unset.
    public func masterGainDecibels() throws -> Double {
        guard let raw = try metaValue(forKey: Self.masterGainMetaKey),
              let db = Double(raw) else { return 0 }
        return db
    }

    /// Persist the global master gain (dB). The API clamps to a reduction-only
    /// range before calling this.
    public func setMasterGainDecibels(_ decibels: Double) throws {
        try queue.sync {
            try setMetaOnQueue(key: Self.masterGainMetaKey, value: String(decibels))
        }
    }

    // MARK: - play forever

    private static let playForeverMetaKey = "play_forever"

    /// Whether Play Forever is on. Off when unset.
    public func playForever() throws -> Bool {
        try metaValue(forKey: Self.playForeverMetaKey) == "1"
    }

    public func setPlayForever(_ enabled: Bool) throws {
        try queue.sync {
            try setMetaOnQueue(key: Self.playForeverMetaKey, value: enabled ? "1" : "0")
        }
    }

    // MARK: - low-level helpers (assume already on the serial queue)

    private func prepareOnQueue(_ sql: String) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw JukeboxDatabaseError.prepare("\(String(cString: sqlite3_errmsg(db))) — \(sql)")
        }
        return stmt
    }

    /// Runs one or more statements with no result rows. Optional positional text
    /// parameters bind first (indices 1…n), then any double parameters bind after
    /// them (indices n+1…), matching the order of `?` placeholders in the SQL.
    private func execOnQueue(_ sql: String, text: [String] = [], doubles: [Double] = []) throws {
        if text.isEmpty && doubles.isEmpty {
            var err: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
                let msg = err.map { String(cString: $0) } ?? "unknown error"
                sqlite3_free(err)
                throw JukeboxDatabaseError.step("\(msg) — \(sql)")
            }
            return
        }
        let stmt = try prepareOnQueue(sql)
        defer { sqlite3_finalize(stmt) }
        for (i, value) in text.enumerated() { bind(stmt, Int32(i + 1), value) }
        for (i, value) in doubles.enumerated() {
            sqlite3_bind_double(stmt, Int32(text.count + i + 1), value)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw JukeboxDatabaseError.step(String(cString: sqlite3_errmsg(db)))
        }
    }

    private func stepPragmaOnQueue(_ sql: String) throws {
        let stmt = try prepareOnQueue(sql)
        defer { sqlite3_finalize(stmt) }
        _ = sqlite3_step(stmt)   // a pragma that returns a row must be stepped
    }

    private func bind(_ stmt: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let c = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: c)
    }
}
