import XCTest
@testable import DJukeboxLiveActivityShared

final class ContentStateTests: XCTestCase {
    func testRoundTripsThroughJSON() throws {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let state = DJukeboxActivityContentState(
            title: "T", artist: "A", album: "B", isPlaying: true, hasTrack: true,
            trackStart: start, trackEnd: start.addingTimeInterval(200),
            mode: .local, server: .searching)
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(DJukeboxActivityContentState.self, from: data), state)
    }

    func testEmptyStateRoundTrips() throws {
        let state = DJukeboxActivityContentState()
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(DJukeboxActivityContentState.self, from: data), state)
    }

    func testDecodesWithoutNextKey() throws {
        let json = #"{"isPlaying":false,"hasTrack":false,"mode":"server","server":"unknown"}"#
        let state = try JSONDecoder().decode(DJukeboxActivityContentState.self, from: Data(json.utf8))
        XCTAssertNil(state.next)
    }

    func testNextRoundTrips() throws {
        let state = DJukeboxActivityContentState(
            title: "T", isPlaying: true, hasTrack: true,
            next: DJukeboxActivityNextTrack(title: "N", artist: "NA", album: nil, duration: 180))
        let data = try JSONEncoder().encode(state)
        let back = try JSONDecoder().decode(DJukeboxActivityContentState.self, from: data)
        XCTAssertEqual(back, state)
        XCTAssertEqual(back.next?.duration, 180)
    }
}
