import AVFoundation
import Foundation
import os
import DJukeboxCommon

public protocol LocalTrackType: TrackFinderType {
    func keepLocal(sha1Hash: String, closure: @escaping @Sendable (Bool) -> Void)
    // Download a batch, a few at a time. The batch holds no reference to this
    // store; the returned task finishes when the batch does.
    func keepLocal(sha1Hashes: [String]) -> Task<Void, Never>
    // Forgets the downloads at once; the files are deleted in the background.
    @MainActor func clearLocalStore()
    var downloadedTracks: [AudioTrack] { get }
    var downloadedTrackMap: [String: AudioTrack] { get }
    // the server's track list, for filling in rows rebuilt from bare files
    @MainActor func adoptMetadata(from tracks: [AudioTrack])
}

public extension LocalTrackType {
    @MainActor func adoptMetadata(from tracks: [AudioTrack]) {}
}

// allow keeping some tracks locally for offline access.
// The downloaded audio files live in
// Library/Application Support/DJukebox/AudioTracks/<sha1>.mp3 (not Caches, which
// iOS may empty; excluded from backup) and the full track metadata for each is
// persisted in a local SQLite database (local_tracks.sqlite3) alongside them.
// The metadata is exactly what the server transferred for the file, except for
// rows rebuilt from a file that had none; those have an empty Filename until the
// server's track list replaces them.
// @unchecked Sendable: implements LocalTrackType (refining the non-isolated
// TrackFinderType), so it can't be @MainActor. Downloads run in TrackDownloads and
// are recorded here on the main actor. The in-memory catalog is read
// from any thread (via TrackCatalog), so it lives behind a lock. See the client
// concurrency note in AsyncAudioPlayer.
public class LocalTracks: LocalCache, LocalTrackType, @unchecked Sendable {

    // moves an older install's library out of Caches on the way
    private static func migratedDirectory(in libraryDirectory: URL?) -> URL? {
        guard let libDir = libraryDirectory else { return nil }
        return LocalCache.migrateDirectory(
          from: libDir.appendingPathComponent("Caches/AudioTracks", isDirectory: true),
          to: libDir.appendingPathComponent("Application Support/DJukebox/AudioTracks",
                                            isDirectory: true))
    }

    private let cacheDir: URL?
    private let databaseURL: URL?
    let downloads: TrackDownloads

    // legacy metadata manifest, migrated into the database once on first launch
    private var tracksJsonURL: URL? {
        return self.cacheDir?.appendingPathComponent("tracks").appendingPathExtension("json")
    }

    private func cacheDirURL(forFilename filename: String, withExtention extention: String) -> URL? {
        return self.cacheDir?.appendingPathComponent(filename).appendingPathExtension(extention)
    }

    // weak: the catalog holds this object, so a strong reference back would keep
    // both (and the database) alive after the client is gone
    private weak var trackFinder: TrackCatalog?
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
    // for tests to wait on
    private(set) var reconcileTask: Task<Void, Never>?
    private(set) var clearTask: Task<Void, Never>?
    // the scan must not bring back files that are waiting to be deleted
    private var clearedDuringReconcile = false

    convenience init(trackFinder: TrackCatalog, environment: ClientEnvironment) {
        self.init(trackFinder: trackFinder,
                  directory: Self.migratedDirectory(in: environment.libraryDirectory),
                  downloads: environment.downloads)
    }

    // Tests pass a temporary directory, or nil to stay off the disk entirely.
    // scanDisk false skips the legacy tracks.json import and the reconcile scan.
    init(trackFinder: TrackCatalog,
         directory: URL?,
         scanDisk: Bool = true,
         downloads: TrackDownloads = .shared) {
        self.trackFinder = trackFinder
        self.cacheDir = directory
        self.databaseURL = directory?.appendingPathComponent(LocalCache.databaseName)
        self.downloads = downloads
        super.init()
        if let directory, let databaseURL {
            LocalCache.excludeFromBackup(directory)
            self.db = LocalDatabase(path: databaseURL.path)
            let stored = self.db?.allTracks() ?? []
            self.catalog.withLock { $0.tracks = stored }
            self.sanitizeDownloadedTracks()
            if scanDisk {
                self.migrateLegacyTracksJsonIfNeeded()
                self.reconcileWithDownloadedFiles()
            }
        }
        downloads.register(self)
    }

    // The SQLite catalog is only an index of what we've downloaded; the audio files
    // are the source of truth. They drift apart in several ways: a file can be
    // gone while its row survives (older installs kept them in Library/Caches,
    // which iOS reclaims), the database can be lost while the files survive (so
    // rows are rebuilt for those), and a past download bug saved HTTP error bodies as <sha1>.mp3 (a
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
        self.reconcileTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            var presentCount = 0
            var drop: [String] = []
            for track in snapshot {
                guard let url = self.cacheDirURL(forFilename: track.SHA1, withExtention: "mp3") else {
                    drop.append(track.SHA1)
                    continue
                }
                let path = url.path
                if Self.isLikelyAudioFile(atPath: path) {
                    presentCount += 1
                } else {
                    drop.append(track.SHA1)
                    // Remove a small non-audio placeholder (e.g. a saved error body) so it
                    // can't waste space or resurrect the row via TrackDownloads' "already
                    // exists" fast-path. Size-guarded so a genuine track is never deleted.
                    if FileManager.default.fileExists(atPath: path),
                       let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber,
                       size.intValue < 65536 {
                        try? FileManager.default.removeItem(atPath: path)
                    }
                }
            }
            Log.i("local catalog reconcile: \(snapshot.count) rows, \(presentCount) valid audio, \(drop.count) missing/invalid")

            let known = Set(snapshot.map { $0.SHA1 })
            var found: [AudioTrack] = []
            for (sha1, url) in self.audioFiles() where !known.contains(sha1) {
                if Self.isLikelyAudioFile(atPath: url.path) {
                    found.append(await LocalTracks.recoveredTrack(sha1: sha1, url: url))
                }
            }
            if !found.isEmpty { Log.i("rebuilding rows for \(found.count) files that had none") }
            let recovered = found
            // decide AND apply the drop on the main actor, serialized with
            // keepLocal's upsert/append: a track re-downloaded mid-scan is in
            // keptDuringReconcile and must not have its fresh row deleted
            await MainActor.run {
                let dropSet = Set(drop).subtracting(self.keptDuringReconcile)
                self.keptDuringReconcile.removeAll()
                // a file may have been downloaded or cleared since the scan saw it
                let current = self.downloadedTrackMap
                let found = self.clearedDuringReconcile ? [] : recovered
                let additions: [AudioTrack] = found.compactMap { track in
                    guard current[track.SHA1] == nil,
                          let url = self.cacheDirURL(forFilename: track.SHA1, withExtention: "mp3"),
                          FileManager.default.fileExists(atPath: url.path)
                    else { return nil }
                    // the server list may already be in; it beats the file's tags
                    return self.fetcher?.trackMap[track.SHA1] ?? track
                }
                self.reconcilePending = false
                guard !dropSet.isEmpty || !additions.isEmpty else { return }
                self.db?.upsert(additions)
                for track in additions { self.insertDownloaded(track) }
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

    private func audioFiles() -> [(sha1: String, url: URL)] {
        guard let cacheDir = self.cacheDir,
              let names = try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)
        else { return [] }
        return names.filter { $0.hasSuffix(".mp3") }.map {
            (sha1: String($0.dropLast(4)), url: cacheDir.appendingPathComponent($0))
        }
    }

    // What the file itself says about a track whose row was lost.
    private static func recoveredTrack(sha1: String, url: URL) async -> AudioTrack {
        let asset = AVURLAsset(url: url)
        let common = (try? await asset.load(.commonMetadata)) ?? []
        let all = (try? await asset.load(.metadata)) ?? []
        func string(_ identifier: AVMetadataIdentifier, in items: [AVMetadataItem]) async -> String? {
            guard let item = AVMetadataItem.metadataItems(from: items,
                                                          filteredByIdentifier: identifier).first,
                  let value = try? await item.load(.stringValue), !value.isEmpty
            else { return nil }
            return value
        }
        var duration: String?
        if let seconds = try? await asset.load(.duration).seconds,
           seconds.isFinite, seconds > 0, seconds < Double(Int32.max)
        {
            let total = Int(seconds.rounded())
            duration = String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        }
        let artist = await string(.commonIdentifierArtist, in: common) ?? "Unknown Artist"
        return AudioTrack(
          Credit: artist, Artist: artist,
          Album: await string(.commonIdentifierAlbumName, in: common),
          Conductor: nil,
          Title: await string(.commonIdentifierTitle, in: common) ?? "Unknown Title",
          Filename: "", SHA1: sha1, Duration: duration,
          AudioBitrate: nil, SampleRate: nil,
          TrackNumber: await string(.id3MetadataTrackNumber, in: all),
          Genre: await string(.id3MetadataContentType, in: all),
          Year: nil, OriginalDate: nil)
    }

    @MainActor
    public func adoptMetadata(from tracks: [AudioTrack]) {
        let current = self.downloadedTrackMap
        let better = tracks.filter { !$0.Filename.isEmpty && current[$0.SHA1]?.Filename.isEmpty == true }
        guard !better.isEmpty else { return }
        self.db?.upsert(better)
        for track in better { self.insertDownloaded(track) }
    }

    // Cheaply decide whether a cached file is really audio by sniffing its first
    // bytes. Every download is saved as <sha1>.mp3 whatever its real format, so
    // this rejects saved HTTP error bodies (JSON/HTML/empty) without reading the
    // whole file or going by the extension.
    static func isLikelyAudioFile(atPath path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        let head: Data
        do {
            // nil at end of file
            head = try handle.read(upToCount: 12) ?? Data()
        } catch {
            Log.w("could not read \(path): \(error)")
            return false
        }
        return Self.looksLikeAudio([UInt8](head))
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

    @MainActor
    public func clearLocalStore() {
        downloads.cancelAll()
        // nothing may be downloaded while the old files are still going away
        downloads.hold()
        if reconcilePending {
            clearedDuringReconcile = true
            keptDuringReconcile.removeAll()
        }
        self.db?.clear()
        self.catalog.withLock { $0 = CatalogState() }
        // everything just went uncached — repaint the browse lists white
        fetcher?.cacheDidChange()

        let cacheDir = self.cacheDir
        clearTask = Task { @MainActor [previous = clearTask, downloads, weak fetcher] in
            await previous?.value
            let kept = await Task.detached(priority: .utility) {
                Self.deleteAudioFiles(in: cacheDir)
            }.value
            downloads.release()
            if kept > 0 { fetcher?.report("Couldn't delete \(kept) cached files") }
        }
    }

    // Removes the cached audio only; the database file stays (its rows are
    // already gone) so the open connection stays valid. Per-file catch: the
    // background reconcile scan can delete a junk placeholder concurrently, and
    // one missing file must not stop the rest. Returns how many are still there.
    private static func deleteAudioFiles(in cacheDir: URL?) -> Int {
        guard let cacheDir,
              let list = try? FileManager.default.contentsOfDirectory(at: cacheDir,
                                                                      includingPropertiesForKeys: nil)
        else { return 0 }
        var kept = 0
        for url in list where url.pathExtension == "mp3" {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                Log.e("error \(error)")
                if FileManager.default.fileExists(atPath: url.path) { kept += 1 }
            }
        }
        return kept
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
        guard let request = downloadRequest(forHash: sha1Hash) else {
            closure(false)
            return
        }
        Task { @MainActor [downloads] in
            closure(await downloads.download(request))
        }
    }

    public func keepLocal(sha1Hashes: [String]) -> Task<Void, Never> {
        downloads.enqueue(sha1Hashes.compactMap { downloadRequest(forHash: $0) })
    }

    private func downloadRequest(forHash sha1Hash: String) -> TrackDownloads.Request? {
        guard let finder = trackFinder,
              let (found, url) = finder.track(forHash: sha1Hash),
              let track = found as? AudioTrack,
              let destination = cacheDirURL(forFilename: track.SHA1, withExtention: "mp3")
        else {
            Log.i("no track for hash \(sha1Hash)")
            return nil
        }
        return TrackDownloads.Request(track: track, source: finder.request(for: url),
                                      destination: destination,
                                      databaseURL: databaseURL)
    }

    // A download finished (maybe one an earlier client asked for). Mutate the
    // catalog (in memory AND the database) on the main actor only, serialized
    // with the reconcile scan's apply step — which also checks
    // keptDuringReconcile so its stale drop list can't delete this fresh row.
    @MainActor
    func record(_ track: AudioTrack) {
        db?.upsert(track)
        if reconcilePending { keptDuringReconcile.insert(track.SHA1) }
        insertDownloaded(track)
        fetcher?.trackWasCached(track)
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
           Self.isLikelyAudioFile(atPath: url.path)
        {
            return (track, url)
        }
        return nil
    }
}
