import Foundation
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

@MainActor
struct RuntimeStatePersistenceTests {
    private func tempURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("RuntimeState.json")
    }

    @Test func periodicSaveDoesNotOverwriteAnUnrestoredSnapshot() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        // not offline: going offline loads the catalog at once and would restore
        let saved = RuntimeState(isOffline: false, playingQueue: .local, playingTrack: "a",
                                 playingTrackPosition: 5, pendingTracks: ["b"])
        saved.save(to: url)
        let before = try Data(contentsOf: url)

        let fetcher = makeFetcher()
        fetcher.initialize(with: saved)   // no catalog yet, so the restore waits
        #expect(fetcher.isAwaitingSavedState)
        fetcher.persistRuntimeState(to: url)

        #expect(try Data(contentsOf: url) == before)
    }

    @Test func remoteModeSaveLeavesTheLocalSnapshotAlone() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        RuntimeState(isOffline: true, playingQueue: .local, playingTrack: "a",
                     playingTrackPosition: 5, pendingTracks: ["b"]).save(to: url)
        let before = try Data(contentsOf: url)

        let fetcher = makeFetcher()
        fetcher.queueType = .remote
        fetcher.persistRuntimeState(to: url)

        #expect(try Data(contentsOf: url) == before)
    }

    @Test func localSaveIsWritten() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let fetcher = makeFetcher()
        fetcher.queueType = .local
        fetcher.persistRuntimeState(to: url)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func savedFileRoundTripsAndLeavesNoTempFiles() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        RuntimeState(isPaused: true, isOffline: true, playingQueue: .local, playingTrack: "a",
                     playingTrackPosition: 83.5, pendingTracks: ["b", "c"]).save(to: url)

        let loaded = RuntimeState.saved(defaultPlayingQueue: .remote, from: url)
        #expect(loaded.isPaused && loaded.isOffline)
        #expect(loaded.playingTrackPosition == 83.5)
        #expect(loaded.pendingTracks == ["b", "c"])
        let files = try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
        #expect(files == ["RuntimeState.json"])
    }
}
