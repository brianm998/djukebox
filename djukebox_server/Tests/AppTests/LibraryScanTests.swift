@testable import App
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
}
