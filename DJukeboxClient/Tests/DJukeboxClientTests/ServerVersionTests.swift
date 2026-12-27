import XCTest
@testable import DJukeboxClient

final class ServerVersionTests: XCTestCase {
    private let app = AppBuild(info: ["CFBundleShortVersionString": "0.1.0",
                                      "CFBundleVersion": "42",
                                      "DJukeboxCommit": "def5678",
                                      "DJukeboxCommitDate": "2026-12-21T10:00:00Z"])

    private func server(_ date: String?) throws -> ServerVersionInfo {
        let extra = date.map { #","commit":"abc1234","date":"\#($0)""# } ?? ""
        let json = #"{"name":"DJukebox","version":"0.1.0"\#(extra)}"#
        return try JSONDecoder().decode(ServerVersionInfo.self, from: Data(json.utf8))
    }

    private func notice(_ app: AppBuild, date: String?) throws -> String? {
        ServerStaleness.notice(app: app, answer: .success(try server(date)))
    }

    func testOldAnswerWithoutBuildFieldsStillDecodes() throws {
        let info = try server(nil)
        XCTAssertEqual(info.version, "0.1.0")
        XCTAssertNil(info.build)
        XCTAssertNil(info.commit)
        XCTAssertNil(info.date)
    }

    func testOlderServerIsReportedWithBothBuilds() throws {
        let text = try XCTUnwrap(notice(app, date: "2026-11-27T08:00:00Z"))
        for part in ["abc1234", "2026-11-27", "def5678", "2026-12-21", "build 42",
                     "install_launch_agent.sh"] {
            XCTAssertTrue(text.contains(part), "\(part) not in: \(text)")
        }
    }

    func testSameNewerOrUndatedServerIsNotReported() throws {
        XCTAssertNil(try notice(app, date: "2026-12-21T10:00:00Z"))
        XCTAssertNil(try notice(app, date: "2026-12-22T10:00:00Z"))
        XCTAssertNil(try notice(app, date: nil))
    }

    func testOnly404CountsAmongFailures() {
        func notice(_ error: Error) -> String? {
            ServerStaleness.notice(app: app, answer: .failure(error))
        }
        XCTAssertNotNil(notice(ServerConnectionError.badStatus(404)))
        XCTAssertNil(notice(ServerConnectionError.badStatus(401)))
        XCTAssertNil(notice(URLError(.cannotConnectToHost)))
        XCTAssertNil(notice(URLError(.timedOut)))
    }

    func testAppWithoutADateOnlyReportsA404() throws {
        // a local Xcode build: the settings are unset and expand to nothing
        let local = AppBuild(info: ["CFBundleShortVersionString": "0.1.0",
                                    "DJukeboxCommit": "", "DJukeboxCommitDate": ""])
        XCTAssertNil(local.date)
        XCTAssertNil(try notice(local, date: "2000-01-01T00:00:00Z"))
        XCTAssertNotNil(ServerStaleness.notice(
            app: local, answer: .failure(ServerConnectionError.badStatus(404))))
    }
}
