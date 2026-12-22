@testable import App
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

    func testSidecarWithoutTitleIsListedUnderItsFileName() throws {
        let database = try JukeboxDatabase(path: root.appendingPathComponent("db.sqlite").path)
        try write("12 Spam", in: music, sha1: "spam", title: nil)

        let finder = TrackFinder()
        database.reconcile(musicDir: music.path, into: finder)
        XCTAssertEqual((finder.audioTrack(forHash: "spam") as? AudioTrack)?.Title, "12 Spam.mp3")
    }
}
