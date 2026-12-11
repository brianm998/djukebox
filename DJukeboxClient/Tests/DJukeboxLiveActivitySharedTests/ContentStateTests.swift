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
}
