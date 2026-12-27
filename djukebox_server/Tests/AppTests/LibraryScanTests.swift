@testable import App
import CryptoKit
import CSQLite
import XCTest

/// Scans of a private library into a private database: no server state.
final class LibraryScanTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
          .appendingPathComponent("djukebox-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("music/sub"),
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? setPermissions(0o755)
        try FileManager.default.removeItem(at: root)
    }

    private var music: URL { root.appendingPathComponent("music", isDirectory: true) }

    private func setPermissions(_ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode],
                                              ofItemAtPath: music.appendingPathComponent("sub").path)
    }

    private func write(_ name: String, in directory: URL, sha1: String, title: String?) throws {
        var sidecar = ["Artist": "Queen", "Band": "Queen", "Filename": "\(name).mp3", "SHA1": sha1]
        sidecar["Title"] = title
        try JSONEncoder().encode(sidecar).write(to: directory.appendingPathComponent("\(name).json"))
        try Data().write(to: directory.appendingPathComponent("\(name).mp3"))
    }

    /// Rewrites a sidecar with `duration`, leaving its modification time alone.
    private func setDuration(_ duration: String, of name: String) throws {
        let url = music.appendingPathComponent("\(name).json")
        let mtime = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate])
        var sidecar = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
        sidecar["Duration"] = duration
        try JSONEncoder().encode(sidecar).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
    }

    private func execute(_ sql: String) throws {
        var db: OpaquePointer?
        defer { sqlite3_close_v2(db) }
        XCTAssertEqual(sqlite3_open(root.appendingPathComponent("db.sqlite").path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
    }

    private func scannedDuration(_ database: JukeboxDatabase, of sha1: String) -> String? {
        let finder = TrackFinder()
        database.reconcile(musicDir: music.path, into: finder)
        return (finder.audioTrack(forHash: sha1) as? AudioTrack)?.Duration
    }

    private func scan(_ database: JukeboxDatabase) -> Set<String> {
        let finder = TrackFinder()
        database.reconcile(musicDir: music.path, into: finder)
        return Set(finder.tracks.keys)
    }

    private func stored(_ database: JukeboxDatabase) throws -> Set<String> {
        let finder = TrackFinder()
        try database.loadStoredCatalog(into: finder)
        return Set(finder.tracks.keys)
    }

    func testLegacyHistoryLines() throws {
        let lines = ["aaa,100,1", "bbb,200.5,0", "", "ccc,300", "ddd,soon,1",
                     "eee,400,1,extra", "fff,500,2", "ggg,600,0"]
        try lines.joined(separator: "\r\n")
          .write(to: root.appendingPathComponent("history_1.txt"), atomically: true, encoding: .utf8)
        // neither is a history file
        try "hhh,700,1".write(to: root.appendingPathComponent("notes.csv"),
                              atomically: true, encoding: .utf8)
        try Data([0xff, 0xfe, 0x00]).write(to: root.appendingPathComponent("._history_1.txt"))

        let events = try History.legacyEvents(inDirectory: root.path)
        XCTAssertEqual(events.map { "\($0.sha1) \($0.time) \($0.fullyPlayed)" },
                       ["aaa 100.0 true", "bbb 200.5 false", "ggg 600.0 false"])
    }

    func testUnreadableLegacyHistoryIsImportedByALaterStart() throws {
        let database = try JukeboxDatabase(path: root.appendingPathComponent("db.sqlite").path)
        let folder = root.appendingPathComponent("history", isDirectory: true)

        // no folder, as when its volume is not mounted
        importLegacyHistoryIfNeeded(into: database, from: folder.path)
        XCTAssertFalse(database.isLegacyHistoryImported())

        // a file that cannot be decoded holds back the whole import
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "aaa,100,1\n".write(to: folder.appendingPathComponent("history_1.txt"),
                                atomically: true, encoding: .utf8)
        let bad = folder.appendingPathComponent("history_2.txt")
        try Data([0xff, 0xfe, 0x00]).write(to: bad)
        importLegacyHistoryIfNeeded(into: database, from: folder.path)
        XCTAssertFalse(database.isLegacyHistoryImported())
        XCTAssertEqual(database.count(ofTable: "play_history"), 0)

        try "bbb,200,0\n".write(to: bad, atomically: true, encoding: .utf8)
        importLegacyHistoryIfNeeded(into: database, from: folder.path)
        XCTAssertTrue(database.isLegacyHistoryImported())
        XCTAssertEqual(database.count(ofTable: "play_history"), 2)

        // once only
        try "ccc,300,1\n".write(to: folder.appendingPathComponent("history_3.txt"),
                                atomically: true, encoding: .utf8)
        importLegacyHistoryIfNeeded(into: database, from: folder.path)
        XCTAssertEqual(database.count(ofTable: "play_history"), 2)
    }

    func testEmptyHistoryDirectoryImportsNothingAndIsNotMarked() throws {
        let database = try JukeboxDatabase(path: root.appendingPathComponent("db.sqlite").path)
        // an empty path would otherwise list the working directory
        importLegacyHistoryIfNeeded(into: database, from: "")
        XCTAssertFalse(database.isLegacyHistoryImported())
        XCTAssertEqual(database.count(ofTable: "play_history"), 0)
    }

    func testDiskErrorLeavesUnseenTracksAvailable() throws {
        let database = try JukeboxDatabase(path: root.appendingPathComponent("db.sqlite").path)
        try write("top", in: music, sha1: "top", title: "Top")
        try write("deep", in: music.appendingPathComponent("sub"), sha1: "deep", title: "Deep")
        XCTAssertEqual(scan(database), ["top", "deep"])

        try setPermissions(0o000)
        XCTAssertEqual(scan(database), ["top", "deep"])
        XCTAssertEqual(try stored(database), ["top", "deep"])

        // without an error, a file that is gone is flagged
        try setPermissions(0o755)
        try FileManager.default.removeItem(at: music.appendingPathComponent("sub/deep.json"))
        XCTAssertEqual(scan(database), ["top"])
        XCTAssertEqual(try stored(database), ["top"])
    }

    func testRepairsDurationsDroppedByAnOlderParserOnce() throws {
        // a whole-second time, so restoring it is exact
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)
        let database = try JukeboxDatabase(path: root.appendingPathComponent("db.sqlite").path)
        for name in ["plain", "none"] {
            try write(name, in: music, sha1: name, title: name)
            try FileManager.default.setAttributes(
              [.modificationDate: mtime],
              ofItemAtPath: music.appendingPathComponent("\(name).json").path)
        }
        try setDuration("0:07:11", of: "plain")
        XCTAssertEqual(scan(database), ["plain", "none"])

        // what an older server left behind: no duration, no parser version
        try execute("UPDATE tracks SET duration=NULL; DELETE FROM meta WHERE key='sidecar_parser_version';")
        XCTAssertEqual(scannedDuration(database, of: "plain"), "0:07:11")
        let finder = TrackFinder()
        try database.loadStoredCatalog(into: finder)
        XCTAssertEqual((finder.audioTrack(forHash: "plain") as? AudioTrack)?.Duration, "0:07:11")

        // from then on unchanged sidecars are not read again, even for rows
        // that still have no duration
        try setDuration("0:01:00", of: "none")
        XCTAssertNil(scannedDuration(database, of: "none"))
    }

    func testSidecarNamingAFileOutsideItsDirectoryIsRefused() throws {
        let database = try JukeboxDatabase(path: root.appendingPathComponent("db.sqlite").path)
        let sub = music.appendingPathComponent("sub")
        try write("ok", in: sub, sha1: "ok", title: "OK")
        try Data().write(to: music.appendingPathComponent("x.mp3"))
        let sidecar = ["Artist": "Queen", "Band": "Queen", "Filename": "../x.mp3", "SHA1": "bad"]
        try JSONEncoder().encode(sidecar).write(to: sub.appendingPathComponent("bad.json"))

        let finder = TrackFinder()
        let report = try database.ingest(directory: sub.path, musicDir: music.path, into: finder)
        XCTAssertEqual(report.ingested, 1)
        XCTAssertEqual(report.failures.count, 1)
        XCTAssertTrue(report.failures.first?.contains("bad.json") ?? false, "\(report.failures)")
        XCTAssertEqual(Set(finder.tracks.keys), ["ok"])

        // a scan refuses it too, and it is no disk error: what is gone is flagged
        XCTAssertEqual(scan(database), ["ok"])
        try FileManager.default.removeItem(at: sub.appendingPathComponent("ok.json"))
        try write("top", in: music, sha1: "top", title: "Top")
        XCTAssertEqual(scan(database), ["top"])
    }

    func testIngestStoresTheSamePathsAsAScan() throws {
        let database = try JukeboxDatabase(path: root.appendingPathComponent("db.sqlite").path)
        try write("deep", in: music.appendingPathComponent("sub"), sha1: "deep", title: "Deep")
        XCTAssertEqual(scan(database), ["deep"])

        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: music)
        let finder = TrackFinder()
        database.reconcile(musicDir: music.path, into: finder)
        for directory in [link.path + "/sub", music.path + "/sub/../sub", music.path] {
            let report = try database.ingest(directory: directory, musicDir: music.path,
                                             into: finder)
            XCTAssertEqual(report.ingested, 1, directory)
        }
        XCTAssertEqual(finder.tracks["deep"]?.1.count, 1)
        try database.loadStoredCatalog(into: finder)
        XCTAssertEqual(finder.tracks["deep"]?.1.count, 1)
    }

    func testSidecarWithoutTitleIsListedUnderItsFileName() throws {
        let database = try JukeboxDatabase(path: root.appendingPathComponent("db.sqlite").path)
        try write("12 Spam", in: music, sha1: "spam", title: nil)

        let finder = TrackFinder()
        database.reconcile(musicDir: music.path, into: finder)
        XCTAssertEqual((finder.audioTrack(forHash: "spam") as? AudioTrack)?.Title, "12 Spam.mp3")
    }

    // MARK: - music with no sidecar

    /// An MP3 of `frames` silent frames (26 ms each) behind an ID3v2.3 tag.
    @discardableResult
    private func writeMP3(_ path: String, frames: Int = 115,
                          tags: [String: String] = [:]) throws -> Data {
        var body = Data()
        for (frame, value) in tags.sorted(by: { $0.key < $1.key }) {
            let text = Data([0]) + Data(value.utf8)
            body += Data(frame.utf8) + Data([0, 0, 0, UInt8(text.count), 0, 0]) + text
        }
        var data = Data()
        if !body.isEmpty {
            let size = [21, 14, 7, 0].map { UInt8((body.count >> $0) & 0x7f) }
            data += Data("ID3".utf8) + Data([3, 0, 0] + size) + body
        }
        // MPEG-1 layer III, 128 kbit/s, 44.1 kHz: 417 bytes a frame
        let frame = Data([0xff, 0xfb, 0x90, 0x00]) + Data(count: 413)
        for _ in 0..<frames { data += frame }
        let url = music.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: url)
        return data
    }

    private func sha1(_ data: Data) -> String {
        Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func open() throws -> JukeboxDatabase {
        try JukeboxDatabase(path: root.appendingPathComponent("db.sqlite").path)
    }

    private func catalog(_ database: JukeboxDatabase) -> [AudioTrack] {
        let finder = TrackFinder()
        database.reconcile(musicDir: music.path, into: finder)
        return finder.tracks.values.compactMap { $0.0 as? AudioTrack }
    }

    private let tags = ["TIT2": "Song", "TPE1": "Singer", "TPE2": "The Band", "TALB": "Record",
                        "TRCK": "3/10", "TCON": "Rock", "TYER": "1999"]

    func testTaggedFileWithoutSidecar() throws {
        let data = try writeMP3("sub/a.mp3", tags: tags)
        // neither hidden files nor ones that are not audio are listed
        try writeMP3(".hidden.mp3", frames: 10)
        try Data("not audio".utf8).write(to: music.appendingPathComponent("protected.m4a"))
        let database = try open()

        let tracks = catalog(database)
        XCTAssertEqual(tracks.count, 1)
        let track = try XCTUnwrap(tracks.first)
        XCTAssertEqual(track.SHA1, sha1(data))
        XCTAssertEqual([track.Title, track.Credit, track.Artist, track.Album, track.TrackNumber,
                        track.Genre, track.Year, track.Duration, track.Filename],
                       ["Song", "Singer", "The Band", "Record", "3/10", "Rock", "1999",
                        "0:00:03", "a.mp3"])

        // the file that is not audio is no disk error: what is gone is flagged
        try writeMP3("b.MP3", frames: 20)
        try FileManager.default.removeItem(at: music.appendingPathComponent("sub/a.mp3"))
        XCTAssertEqual(catalog(database).map(\.Title), ["b"])
        XCTAssertEqual(try stored(database).count, 1)
    }

    func testUntaggedFilesAreNamedFromTheirPaths() throws {
        try writeMP3("Masterplan=Aeronautics=04=I'm_Not_Afraid.mp3", frames: 10)
        try writeMP3("Some_One=A_Song.mp3", frames: 11)
        try writeMP3("The_Artist/The Album/A_Title.mp3", frames: 12)
        try writeMP3("loose.Mp3", frames: 13)

        let names = try catalog(open()).map {
            [$0.Artist, $0.Credit, $0.Album ?? "-", $0.TrackNumber ?? "-", $0.Title]
              .joined(separator: "|")
        }
        XCTAssertEqual(Set(names), [
            "Masterplan|Masterplan|Aeronautics|04|I'm Not Afraid",
            "Some One|Some One|-|-|A Song",
            "The Artist|The Artist|The Album|-|A Title",
            "Unknown Artist|Unknown Artist|-|-|loose",
        ])
    }

    func testSidecarAddedLaterReplacesTheTagEntry() throws {
        for viaIngest in [false, true] {
            // the sidecar's hash is the file's, or not
            for sameHash in [true, false] {
                let data = try writeMP3("a.mp3", tags: tags)
                let database = try open()
                let finder = TrackFinder()
                database.reconcile(musicDir: music.path, into: finder)
                XCTAssertEqual(Array(finder.tracks.keys), [sha1(data)])

                let hash = sameHash ? sha1(data) : "other"
                let sidecar = ["Artist": "Queen", "Band": "Queen", "Title": "From Sidecar",
                               "Filename": "a.mp3", "SHA1": hash]
                try JSONEncoder().encode(sidecar)
                  .write(to: music.appendingPathComponent("a.json"))
                if viaIngest {
                    let report = try database.ingest(directory: music.path,
                                                     musicDir: music.path, into: finder)
                    XCTAssertEqual(report.ingested, 1)
                } else {
                    database.reconcile(musicDir: music.path, into: finder)
                }
                XCTAssertEqual(Array(finder.tracks.keys), [hash])
                XCTAssertEqual(finder.tracks[hash]?.1.count, 1)
                XCTAssertEqual((finder.audioTrack(forHash: hash) as? AudioTrack)?.Title,
                               "From Sidecar")
                XCTAssertEqual(try stored(database), [hash])
                XCTAssertEqual(database.count(ofTable: "track_files"), 1)

                for name in ["a.json", "a.mp3"] {
                    try FileManager.default.removeItem(at: music.appendingPathComponent(name))
                }
                try FileManager.default.removeItem(at: root.appendingPathComponent("db.sqlite"))
            }
        }
    }

    func testACopyWithoutSidecarDoesNotOverrideTheSidecar() throws {
        let data = try writeMP3("a.mp3", tags: tags)
        try writeMP3("sub/copy.mp3", tags: tags)
        let sidecar = ["Artist": "Queen", "Band": "Queen", "Title": "From Sidecar",
                       "Filename": "a.mp3", "SHA1": sha1(data)]
        try JSONEncoder().encode(sidecar).write(to: music.appendingPathComponent("a.json"))
        let database = try open()

        XCTAssertEqual(catalog(database).map(\.Title), ["From Sidecar"])
        XCTAssertEqual(catalog(database).map(\.Title), ["From Sidecar"])
    }

    func testUnchangedFilesAreNotHashedAgain() throws {
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)
        let url = music.appendingPathComponent("a.mp3")
        let data = try writeMP3("a.mp3", frames: 20)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        let database = try open()
        XCTAssertEqual(scan(database), [sha1(data)])

        // other content under the same time: only hashing it would tell
        let other = try writeMP3("a.mp3", frames: 21)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
        XCTAssertEqual(scan(database), [sha1(data)])

        try FileManager.default.setAttributes([.modificationDate: mtime.addingTimeInterval(1)],
                                              ofItemAtPath: url.path)
        XCTAssertEqual(scan(database), [sha1(other)])
        XCTAssertEqual(try stored(database), [sha1(other)])
    }

    func testBatchesAreSavedAndPublishedDuringTheScan() throws {
        for index in 1...3 { try writeMP3("\(index).mp3", frames: 10 + index) }
        let database = try open()
        database.directBatchSize = 2
        let finder = TrackFinder()
        var published: [Int] = []
        var saved: [Int] = []
        database.afterDirectBatch = {
            published.append(finder.tracks.count)
            // what a restart would find
            saved.append((try? self.stored(database).count) ?? -1)
        }
        database.reconcile(musicDir: music.path, into: finder)
        XCTAssertEqual(published, [2, 3])
        XCTAssertEqual(saved, [2, 3])
    }

    func testDiscoverReadsFilesWithoutSidecarAndLeavesTheFolderAlone() throws {
        try writeMP3("sub/a.mp3", tags: tags)
        try writeMP3("sub/b.mp3", frames: 10)
        try Data().write(to: music.appendingPathComponent("sub/empty.mp3"))
        func contents() throws -> [String] {
            try FileManager.default.subpathsOfDirectory(atPath: music.path).sorted().map {
                let path = music.appendingPathComponent($0).path
                let attributes = try FileManager.default.attributesOfItem(atPath: path)
                return "\($0) \(attributes[.size]!) \(attributes[.modificationDate]!)"
            }
        }
        let before = try contents()
        let database = try open()
        let finder = TrackFinder()
        for _ in 1...2 {
            let report = try database.ingest(directory: music.path + "/sub",
                                             musicDir: music.path, into: finder)
            XCTAssertEqual(report.ingested, 2)
            XCTAssertEqual(report.failures.count, 1)
        }
        XCTAssertEqual(finder.tracks.count, 2)
        // a scan stores the same paths
        XCTAssertEqual(scan(database).count, 2)
        XCTAssertEqual(database.count(ofTable: "track_files"), 2)
        XCTAssertEqual(try contents(), before)
    }
}
