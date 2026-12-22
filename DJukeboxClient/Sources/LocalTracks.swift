import Foundation
import os
import DJukeboxCommon

public protocol LocalTrackType: TrackFinderType {
    func keepLocal(sha1Hash: String, closure: @escaping @Sendable (Bool) -> Void)
    func clearLocalStore()
    var downloadedTracks: [AudioTrack] { get }
    var downloadedTrackMap: [String: AudioTrack] { get }
}

// allow keeping some tracks locally for offline access.
// The downloaded audio files live in Caches/AudioTracks/<sha1>.mp3 and the full
// track metadata for each is persisted in a local SQLite database
// (local_tracks.sqlite3) alongside them. The metadata is exactly what the server
// transferred for the file; no play history is stored locally.
// @unchecked Sendable: implements LocalTrackType (refining the non-isolated
// TrackFinderType), so it can't be @MainActor. Downloads and the metadata store are
// serialized through the download completion path. The in-memory catalog is read
// from any thread (via TrackCatalog), so it lives behind a lock. See the client
// concurrency note in AsyncAudioPlayer.
public class LocalTracks: LocalCache, LocalTrackType, @unchecked Sendable {

    private static var defaultCacheDir: URL? {
        return LocalCache.urlForLibrary(appending: ["Caches", "AudioTracks"])
    }

    private static var defaultDatabaseURL: URL? {
        return defaultCacheDir?.appendingPathComponent("local_tracks").appendingPathExtension("sqlite3")
    }

    private var cacheDir: URL? {
        return Self.defaultCacheDir
    }

    // legacy metadata manifest, migrated into the database once on first launch
    private var tracksJsonURL: URL? {
        return self.cacheDir?.appendingPathComponent("tracks").appendingPathExtension("json")
    }

    private func cacheDirURL(forFilename filename: String, withExtention extention: String) -> URL? {
        return self.cacheDir?.appendingPathComponent(filename).appendingPathExtension(extention)
    }

    let trackFinder: TrackCatalog
    private var db: LocalDatabase?

    // The same database also holds plays/skips waiting to be uploaded.
    public var pendingHistoryStore: LocalDatabase? { db }

    // Weak back-reference to the owning TrackFetcher, used ONLY to nudge its
    // @Published cache-status UI to refresh after a download/reconcile/clear
    // (fetcher.refreshTracks() / cacheDidChange()). Set by Client after both are
    // constructed (LocalTracks needs `catalog`, a property of TrackFetcher, to
    // exist first). Every use is already inside a MainActor.run / Task { @MainActor
    // in } block below, so hopping onto the fetcher's actor here is a no-op.
    public weak var fetcher: TrackFetcher?

    // SHA1s kept (downloaded) while the background reconcile scan was running;
    // main-queue only. The scan's drop list is a snapshot from init, so anything
    // in here must survive the apply step — its file was just written.
    private var keptDuringReconcile = Set<String>()
    private var reconcilePending = true

    public convenience init(trackFinder: TrackCatalog) {
        self.init(trackFinder: trackFinder,
                  databaseURL: Self.defaultDatabaseURL,
                  scanDisk: true)
    }

    // Tests pass a nil databaseURL and scanDisk false, which leaves the real
    // Caches directory alone (no legacy migration, no reconcile scan).
    init(trackFinder: TrackCatalog, databaseURL: URL?, scanDisk: Bool) {
        self.trackFinder = trackFinder
        super.init()
        if let databaseURL {
            self.db = LocalDatabase(path: databaseURL.path)
        }
        let stored = self.db?.allTracks() ?? []
        self.catalog.withLock { $0.tracks = stored }
        self.sanitizeDownloadedTracks()
        if scanDisk {
            self.migrateLegacyTracksJsonIfNeeded()
            self.reconcileWithDownloadedFiles()
        }
    }

    // The SQLite catalog is only an index of what we've downloaded; the audio files
    // are the source of truth. They drift apart in two ways: iOS reclaims
    // Library/Caches under storage pressure (deleting the .mp3 while the row
    // survives), and a past download bug saved HTTP error bodies as <sha1>.mp3 (a
    // "present" file that isn't audio). Either way offline mode listed tracks that
    // don't really exist. Keep only rows whose file is genuinely an audio file,
    // prune the rest, and delete any bogus placeholder so the catalog self-heals.
    //
    // The scan opens every cached file (~8 seconds for a 10k-track cache), and it
    // used to run inline in init — on the main thread, stalling the whole connect
    // flow at app startup. It now scans a snapshot of the catalog on a background
    // queue and applies the result on the main queue as a subtraction, so tracks
    // downloaded while the scan was running are kept. Until it lands, offline
    // browsing may briefly list a track whose file is gone — the same staleness
    // the catalog already had before this launch.
    private func reconcileWithDownloadedFiles() {
        let snapshot = self.downloadedTracks
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            var presentCount = 0
            var drop: [String] = []
            for track in snapshot {
                guard let url = self.cacheDirURL(forFilename: track.SHA1, withExtention: "mp3") else {
                    drop.append(track.SHA1)
                    continue
                }
                let path = url.path
                if self.isLikelyAudioFile(atPath: path) {
                    presentCount += 1
                } else {
                    drop.append(track.SHA1)
                    // Remove a small non-audio placeholder (e.g. a saved error body) so it
                    // can't waste space or resurrect the row via download()'s "already
                    // exists" fast-path. Size-guarded so a genuine track is never deleted.
                    if FileManager.default.fileExists(atPath: path),
                       let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber,
                       size.intValue < 65536 {
                        try? FileManager.default.removeItem(atPath: path)
                    }
                }
            }
            Log.i("local catalog reconcile: \(snapshot.count) rows, \(presentCount) valid audio, \(drop.count) missing/invalid")
            // decide AND apply the drop on the main actor, serialized with
            // keepLocal's upsert/append: a track re-downloaded mid-scan is in
            // keptDuringReconcile and must not have its fresh row deleted
            await MainActor.run {
                let dropSet = Set(drop).subtracting(self.keptDuringReconcile)
                self.keptDuringReconcile.removeAll()
                self.reconcilePending = false
                guard !dropSet.isEmpty else { return }
                self.db?.delete(shas: Array(dropSet))
                self.catalog.withLock { $0.tracks.removeAll { dropSet.contains($0.SHA1) } }
                self.sanitizeDownloadedTracks()
                if let fetcher = self.fetcher {
                    if fetcher.useLocalContentOnly {
                        // the UI is showing the local catalog (offline mode) and it
                        // just changed underneath it — republish (this also re-tints)
                        fetcher.refreshTracks()
                    } else {
                        // online: catalog is unchanged, but some rows are no longer
                        // cached — re-tint the browse lists
                        fetcher.cacheDidChange()
                    }
                }
            }
        }
    }

    // Cheaply decide whether a cached file is really audio by sniffing its first
    // bytes. Every download is saved as <sha1>.mp3 whatever its real format, so
    // this rejects saved HTTP error bodies (JSON/HTML/empty) without reading the
    // whole file or going by the extension.
    private func isLikelyAudioFile(atPath path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        return Self.looksLikeAudio([UInt8](handle.readData(ofLength: 12)))
    }

    // Accepts an "ID3" tag, an MPEG/ADTS frame sync, an ISO media "ftyp" box
    // (m4a/mp4), FLAC, Ogg, WAV and AIFF.
    static func looksLikeAudio(_ head: [UInt8]) -> Bool {
        func has(_ magic: String, at offset: Int = 0) -> Bool {
            head.dropFirst(offset).starts(with: magic.utf8)
        }
        if has("ID3") || has("fLaC") || has("OggS") { return true }
        if has("ftyp", at: 4) { return true }   // the box size comes first
        if has("RIFF") && has("WAVE", at: 8) { return true }
        if has("FORM") && (has("AIFF", at: 8) || has("AIFC", at: 8)) { return true }
        return head.count >= 3 && head[0] == 0xFF && (head[1] & 0xE0) == 0xE0
    }

    public func clearLocalStore() {
        if let cacheDir = self.cacheDir,
           let list = try? FileManager.default.contentsOfDirectory(at: cacheDir,
                                                                   includingPropertiesForKeys: nil)
        {
            // remove the cached audio only; leave the database file (its
            // contents are emptied below) so the open connection stays valid.
            // Per-file catch: the background reconcile scan can delete a junk
            // placeholder concurrently, and one missing file must not abort
            // the clear before the database/catalog resets below.
            for url in list where url.pathExtension == "mp3" {
                do {
                    try FileManager.default.removeItem(at: url)
                } catch {
                    Log.e("error \(error)")
                }
            }
        }
        self.db?.clear()
        self.catalog.withLock { $0 = CatalogState() }
        // everything just went uncached — repaint the browse lists white. This is a
        // non-isolated method (part of LocalTrackType) that may be called from the
        // main actor (TrackFetcher.clearCache()) or elsewhere, so hop explicitly
        // rather than assume the caller's context.
        Task { @MainActor [weak fetcher] in
            fetcher?.cacheDidChange()
        }
    }

    fileprivate func download(url: URL,
                              toFilename filename: String,
                              andExtention extention: String,
                              closure: @escaping @Sendable (Bool) -> Void)
    {
        Task { @MainActor in
            if let _ = LocalCache.libDir,
               let destURL = self.cacheDirURL(forFilename: filename, withExtention: extention)
            {
                if FileManager.default.fileExists(atPath: destURL.path),
                   self.isLikelyAudioFile(atPath: destURL.path)
                {
                    Log.i("\(destURL.path) already exists")
                    closure(true)
                } else {
                    // whatever is there isn't audio (e.g. an old saved error
                    // body) — clear it so it can't satisfy this fast-path again
                    // or collide with the download's moveItem below
                    try? FileManager.default.removeItem(atPath: destURL.path)
                    do {
                        let (localURL, urlResponse) = try await URLSession.shared.download(from: url)
                        // download(from:) writes the response body to localURL even for
                        // HTTP errors (401/404/5xx), so we MUST check the status — else
                        // an error page gets saved as <sha1>.mp3 and recorded as a real
                        // downloaded track (junk that can't play).
                        let status = (urlResponse as? HTTPURLResponse)?.statusCode ?? 0
                        if (200..<300).contains(status) {
                            Log.i("moving from \(localURL) to \(destURL)")
                            try FileManager.default.moveItem(atPath: localURL.path, toPath: destURL.path)
                            closure(true)
                        } else {
                            Log.w("download failed for \(filename): HTTP \(status)")
                            closure(false)
                        }
                    } catch {
                        Log.w("error: \(error)")
                        closure(false)
                    }
                }
            } else {
                closure(false)
            }
        }
    }

    private func download(sha1Hash: String, closure: @escaping @Sendable (AudioTrackType?) -> Void) {
        if let (track, url) = trackFinder.track(forHash: sha1Hash) {
            self.download(url: url, toFilename: track.SHA1, andExtention: "mp3") { success in
                if success {
                    closure(track)
                } else {
                    closure(nil)
                }
            }
        } else {
            closure(nil)
            Log.i("no track for hash \(sha1Hash)")
        }
    }

    // The in-memory catalog: the track list and its SHA1 index, always updated
    // together under one lock. Writers also keep to the main actor, for ordering
    // against the database and the reconcile scan.
    private struct CatalogState {
        var tracks: [AudioTrack] = []
        var map: [String: AudioTrack] = [:]
    }

    private let catalog = OSAllocatedUnfairLock(initialState: CatalogState())

    // snapshots, safe to read from any thread
    public var downloadedTracks: [AudioTrack] { catalog.withLock { $0.tracks } }
    public var downloadedTrackMap: [String: AudioTrack] { catalog.withLock { $0.map } }

    private func downloadedTrack(forHash sha1Hash: String) -> AudioTrack? {
        return catalog.withLock { $0.map[sha1Hash] }
    }

    // Full dedupe (by SHA1) and index rebuild, for loading and reconcile.
    func sanitizeDownloadedTracks() {
        catalog.withLock { state in
            state.tracks = Array(Set(state.tracks))
            state.map = [:]
            for track in state.tracks {
                state.map[track.SHA1] = track
            }
        }
    }

    // Add one track without rebuilding the catalog. A SHA1 already present is
    // replaced in place, so the newest metadata wins (as in the database).
    func insertDownloaded(_ track: AudioTrack) {
        catalog.withLock { state in
            if state.map[track.SHA1] != nil,
               let index = state.tracks.firstIndex(of: track)
            {
                state.tracks[index] = track
            } else {
                state.tracks.append(track)
            }
            state.map[track.SHA1] = track
        }
    }

    // One-time import of the old tracks.json manifest into the database. Runs
    // only when the database has no tracks yet; the manifest file is left in
    // place (non-destructive).
    private func migrateLegacyTracksJsonIfNeeded() {
        guard self.downloadedTracks.isEmpty else { return }
        guard let legacy = self.loadLegacyTrackList(), !legacy.isEmpty else { return }
        Log.i("migrating \(legacy.count) tracks from tracks.json into the local database")
        for track in legacy { self.db?.upsert(track) }
        self.catalog.withLock { $0.tracks = legacy }
        self.sanitizeDownloadedTracks()
    }

    private func loadLegacyTrackList() -> [AudioTrack]? {
        if let tracksJsonURL = self.tracksJsonURL {
            do {
                return try JSONDecoder().decode([AudioTrack].self,
                                                from: try Data(contentsOf: tracksJsonURL))
            } catch {
                Log.i("no legacy tracks.json to migrate: \(error)")
            }
        }
        return nil
    }

    public func keepLocal(sha1Hash: String, closure: @escaping @Sendable (Bool) -> Void) {
        self.download(sha1Hash: sha1Hash) { track in
            if let track = track as? AudioTrack {
                // mutate the catalog (in memory AND the database) on the main
                // actor only, serialized with the reconcile scan's apply step —
                // which also checks keptDuringReconcile so its stale drop list
                // can't delete this fresh row
                Task { @MainActor in
                    self.db?.upsert(track)
                    if self.reconcilePending { self.keptDuringReconcile.insert(track.SHA1) }
                    self.insertDownloaded(track)
                    // a newly cached track re-tints its artist/album/song rows
                    self.fetcher?.cacheDidChange()
                    closure(true)
                }
            } else {
                Log.w("couldn't download \(String(describing: track))")
                closure(false)
            }
        }
    }

    public func audioTrack(forHash sha1Hash: String) -> AudioTrackType? {
        if let track = self.downloadedTrack(forHash: sha1Hash) {
            return track
        }
        return nil
    }

    public func track(forHash sha1Hash: String) -> (AudioTrackType, URL)? {
        if let track = self.downloadedTrack(forHash: sha1Hash),
           let url = self.cacheDirURL(forFilename: track.SHA1, withExtention: "mp3"),
           // a stale row (file evicted by iOS / junk placeholder) must never
           // reach the player: a missing file makes a failed AVPlayerItem that
           // wedges the doghouse queue. The reconcile scan prunes such rows
           // asynchronously, so until it lands this sniff (a 12-byte read) is
           // what makes them fall through to the server stream URL instead.
           self.isLikelyAudioFile(atPath: url.path)
        {
            return (track, url)
        }
        return nil
    }
}
