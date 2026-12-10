import Foundation
import Testing
@testable import DJukeboxClient

struct RuntimeStateTests {
    @Test func roundTrips() throws {
        let state = RuntimeState(isPaused: true,
                                 isOffline: true,
                                 playingQueue: .remote,
                                 playingTrack: "a",
                                 playingTrackPosition: 12.5,
                                 pendingTracks: ["b", "c"])

        let decoded = try RuntimeState.decoded(from: state.encoded())

        #expect(decoded.isPaused)
        #expect(decoded.isOffline)
        #expect(decoded.playingQueue == .remote)
        #expect(decoded.playingTrack == "a")
        #expect(decoded.playingTrackPosition == 12.5)
        #expect(decoded.pendingTracks == ["b", "c"])
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func nonFinitePositionDecodesAsNil(position: Double) throws {
        let state = RuntimeState(playingQueue: .local,
                                 playingTrack: "a",
                                 playingTrackPosition: position)

        let decoded = try RuntimeState.decoded(from: state.encoded())

        #expect(decoded.playingTrackPosition == nil)
        #expect(decoded.playingTrack == "a")
    }

    // A fresh temporary directory per test, so nothing touches ~/Library/State.
    private func stateURL() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RuntimeStateTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("RuntimeState.json")
    }

    @Test func savesAndLoadsThroughAFile() throws {
        let url = try stateURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        RuntimeState(isPaused: true,
                     isOffline: false,
                     playingQueue: .local,
                     playingTrack: "a",
                     playingTrackPosition: 3.25,
                     pendingTracks: ["b"]).save(to: url)

        let loaded = RuntimeState.saved(defaultPlayingQueue: .remote, from: url)

        #expect(loaded.isPaused)
        #expect(!loaded.isOffline)
        #expect(loaded.playingQueue == .local)
        #expect(loaded.playingTrack == "a")
        #expect(loaded.playingTrackPosition == 3.25)
        #expect(loaded.pendingTracks == ["b"])
    }

    @Test(arguments: [PlayingQueueType.local, .remote])
    func missingFileFallsBackToDefaults(queue: PlayingQueueType) throws {
        let url = try stateURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let loaded = RuntimeState.saved(defaultPlayingQueue: queue, from: url)

        #expect(loaded.playingQueue == queue)
        #expect(!loaded.isPaused)
        #expect(!loaded.isOffline)
        #expect(loaded.playingTrack == nil)
        #expect(loaded.playingTrackPosition == nil)
        #expect(loaded.pendingTracks.isEmpty)
    }

    @Test func corruptFileFallsBackToDefaultsAndIsRemoved() throws {
        let url = try stateURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try Data("{ not json".utf8).write(to: url)

        let loaded = RuntimeState.saved(defaultPlayingQueue: .remote, from: url)

        #expect(loaded.playingQueue == .remote)
        #expect(loaded.playingTrack == nil)
        #expect(loaded.pendingTracks.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func nilURLFallsBackToDefaults() {
        let loaded = RuntimeState.saved(defaultPlayingQueue: .local, from: nil)
        #expect(loaded.playingQueue == .local)
        #expect(loaded.playingTrack == nil)
    }
}
