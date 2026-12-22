import DJukeboxCommon
import Foundation
import Testing
@testable import DJukeboxClient

struct LocalTracksTests {
    private func makeStore() -> LocalTracks {
        LocalTracks(trackFinder: TrackCatalog(serverURL: "", authHeaderValue: "local"),
                    directory: nil)
    }

    private func open(_ directory: URL) async -> LocalTracks {
        let store = LocalTracks(trackFinder: TrackCatalog(serverURL: "", authHeaderValue: "local"),
                                directory: directory)
        await store.reconcileTask?.value
        return store
    }

    private func temporaryLibrary() throws -> (root: URL, legacy: URL, current: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-tracks-\(UUID().uuidString)", isDirectory: true)
        let legacy = root.appendingPathComponent("Caches/AudioTracks", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        return (root, legacy,
                root.appendingPathComponent("Application Support/DJukebox/AudioTracks", isDirectory: true))
    }

    // an ID3v2.3 title and artist followed by silent MPEG frames
    private func writeAudio(_ hash: String, title: String, in directory: URL) throws {
        func frame(_ id: String, _ value: String) -> [UInt8] {
            let body: [UInt8] = [0] + Array(value.utf8)
            return Array(id.utf8) + [0, 0, 0, UInt8(body.count), 0, 0] + body
        }
        let frames = frame("TIT2", title) + frame("TPE1", "Tagged Artist")
        var bytes = Array("ID3".utf8) + [3, 0, 0, 0, 0, 0, UInt8(frames.count)] + frames
        for _ in 0..<80 {
            bytes += [0xFF, 0xFB, 0x90, 0x00] + [UInt8](repeating: 0, count: 413)
        }
        try Data(bytes).write(to: directory.appendingPathComponent("\(hash).mp3"))
    }

    private func seed(_ directory: URL, _ hashes: [String]) throws {
        let db = try #require(LocalDatabase(path: directory.appendingPathComponent("local_tracks.sqlite3").path))
        for hash in hashes {
            try writeAudio(hash, title: "tag \(hash)", in: directory)
            db.upsert(track(hash, title: "stored \(hash)"))
        }
        db.appendPendingHistory(ServerHistoryEntry(hash: "a", time: 10, fullyPlayed: true))
    }

    @Test func existingLibraryIsFoundAfterTheMove() async throws {
        let dirs = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        try seed(dirs.legacy, ["a", "b"])

        let used = LocalCache.migrateDirectory(from: dirs.legacy, to: dirs.current)
        #expect(used == dirs.current)
        #expect(!FileManager.default.fileExists(atPath: dirs.legacy.path))

        let store = await open(used)
        #expect(Set(store.downloadedTracks.map { $0.Title }) == ["stored a", "stored b"])
        #expect(store.track(forHash: "a") != nil)
        #expect(store.pendingHistoryStore?.oldestPendingHistory()?.entry.hash == "a")
        #expect(try used.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
    }

    @Test func interruptedMigrationFinishesOnTheNextLaunch() async throws {
        let dirs = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        try seed(dirs.legacy, ["a", "b"])
        // one audio file made it across before the interruption
        try FileManager.default.createDirectory(at: dirs.current, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: dirs.legacy.appendingPathComponent("a.mp3"),
                                         to: dirs.current.appendingPathComponent("a.mp3"))

        let used = LocalCache.migrateDirectory(from: dirs.legacy, to: dirs.current)
        #expect(!FileManager.default.fileExists(atPath: dirs.legacy.path))

        let store = await open(used)
        #expect(Set(store.downloadedTracks.map { $0.Title }) == ["stored a", "stored b"])
        #expect(store.track(forHash: "b") != nil)
        #expect(store.pendingHistoryStore?.oldestPendingHistory()?.entry.hash == "a")
    }

    @Test func failedMoveKeepsUsingTheOldDirectory() throws {
        let dirs = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        try seed(dirs.legacy, ["a"])
        // a file where a parent directory should be makes the move fail
        try Data().write(to: dirs.root.appendingPathComponent("Application Support"))

        #expect(LocalCache.migrateDirectory(from: dirs.legacy, to: dirs.current) == dirs.legacy)
        #expect(FileManager.default.fileExists(atPath: dirs.legacy.appendingPathComponent("a.mp3").path))
    }

    @MainActor
    @Test func losingOnlyTheDatabaseRecoversTheFiles() async throws {
        let dirs = try temporaryLibrary()
        defer { try? FileManager.default.removeItem(at: dirs.root) }
        try writeAudio("a", title: "Tagged Title", in: dirs.legacy)

        let store = await open(dirs.legacy)
        #expect(store.downloadedTracks.map { $0.SHA1 } == ["a"])
        #expect(store.audioTrack(forHash: "a")?.Title == "Tagged Title")
        #expect(store.downloadedTracks.first?.Artist == "Tagged Artist")
        #expect(store.track(forHash: "a") != nil)

        // the server's metadata replaces what came from the tags, and persists
        store.adoptMetadata(from: [track("a", title: "Server Title"), track("z", title: "Not cached")])
        #expect(store.downloadedTracks.map { $0.Title } == ["Server Title"])
        let reopened = await open(dirs.legacy)
        #expect(reopened.downloadedTracks.map { $0.Title } == ["Server Title"])
    }

    private func track(_ hash: String, title: String) -> AudioTrack {
        AudioTrack(Credit: "Credit", Artist: "Artist", Album: "Album", Conductor: nil,
                   Title: title, Filename: "\(hash).mp3", SHA1: hash, Duration: nil,
                   AudioBitrate: nil, SampleRate: nil, TrackNumber: nil,
                   Genre: nil, Year: nil, OriginalDate: nil)
    }

    @Test func insertingKeepsTheCatalogConsistentAndDeduped() {
        let store = makeStore()
        var latestTitle: [String: String] = [:]

        // 500 inserts over 200 distinct hashes, each with its own title
        for i in 0..<500 {
            let hash = "sha\(i % 200)"
            store.insertDownloaded(track(hash, title: "title\(i)"))
            latestTitle[hash] = "title\(i)"
        }

        let tracks = store.downloadedTracks
        let map = store.downloadedTrackMap
        #expect(tracks.count == 200)
        #expect(map.count == 200)
        #expect(Set(tracks.map { $0.SHA1 }) == Set(latestTitle.keys))
        #expect(Set(map.keys) == Set(latestTitle.keys))
        #expect(tracks.allSatisfy { $0.Title == latestTitle[$0.SHA1] })
        #expect(map.allSatisfy { $0.value.SHA1 == $0.key && $0.value.Title == latestTitle[$0.key] })
        #expect(store.audioTrack(forHash: "sha0")?.Title == latestTitle["sha0"])
    }

    // a directory opens for reading but every read of it fails
    @Test func aFailedReadIsNotAudio() {
        #expect(!LocalTracks.isLikelyAudioFile(atPath: FileManager.default.temporaryDirectory.path))
    }

    // the first bytes of a file: each "\u{..}" below is a single byte
    private func bytes(_ text: String) -> [UInt8] {
        text.unicodeScalars.map { UInt8($0.value) }
    }

    @Test func sniffAcceptsTheFormatsTheServerServes() {
        let heads = [
            "ID3\u{04}\u{00}\u{00}\u{00}\u{00}\u{00}\u{00}\u{00}\u{00}",
            "\u{FF}\u{FB}\u{90}\u{64}",                  // MPEG frame sync
            "\u{FF}\u{F1}\u{50}\u{80}",                  // ADTS AAC
            "\u{00}\u{00}\u{00}\u{20}ftypM4A ",
            "\u{00}\u{00}\u{00}\u{18}ftypisom",
            "fLaC\u{00}\u{00}\u{00}\u{22}",
            "OggS\u{00}\u{02}",
            "RIFF\u{24}\u{08}\u{00}\u{00}WAVE",
            "FORM\u{00}\u{00}\u{08}\u{00}AIFF",
            "FORM\u{00}\u{00}\u{08}\u{00}AIFC",
        ]
        for head in heads {
            #expect(LocalTracks.looksLikeAudio(bytes(head)), "\(bytes(head))")
        }
    }

    @Test func sniffRejectsErrorBodiesAndShortFiles() {
        let heads = [
            "",
            "ftyp",
            "\u{00}\u{00}\u{00}\u{20}fty",
            "ID",
            "\u{FF}\u{FB}",
            "{\"error\":true,",
            "<!DOCTYPE html>",
            "<html><body>",
            String(repeating: "\u{00}", count: 12),
            "RIFF\u{24}\u{08}\u{00}\u{00}AVI ",
            "FORM\u{00}\u{00}\u{08}\u{00}ILBM",
            "\u{FF}\u{00}\u{00}\u{00}",
        ]
        for head in heads {
            #expect(!LocalTracks.looksLikeAudio(bytes(head)), "\(bytes(head))")
        }
    }
}
