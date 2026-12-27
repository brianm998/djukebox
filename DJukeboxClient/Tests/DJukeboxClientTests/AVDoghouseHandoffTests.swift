import AVFoundation
import Foundation
import os
import Testing
import DJukeboxCommon
@testable import DJukeboxClient

private final class RecordingHistory: HistoryWriterType, Sendable {
    private let entries = OSAllocatedUnfairLock(initialState: [String]())
    var all: [String] { entries.withLock { $0 } }
    func writePlay(of sha1: String, at date: Date) throws { entries.withLock { $0.append("play \(sha1)") } }
    func writeSkip(of sha1: String, at date: Date) throws { entries.withLock { $0.append("skip \(sha1)") } }
}

// Records where the player was each time it was told to play, and can refuse or
// delay the exact seek.
private final class SpyPlayer: AVQueuePlayer {
    enum ExactSeek { case works, fails, isSlow }
    nonisolated(unsafe) var exactSeek = ExactSeek.works
    nonisolated(unsafe) var playedFrom: [TimeInterval] = []
    nonisolated(unsafe) var tolerantSeeks = 0

    override func play() {
        playedFrom.append(CMTimeGetSeconds(currentTime()))
        super.play()
    }

    override func seek(to time: CMTime,
                       completionHandler: @escaping @Sendable (Bool) -> Void) {
        tolerantSeeks += 1
        super.seek(to: time, completionHandler: completionHandler)
    }

    override func seek(to time: CMTime, toleranceBefore: CMTime, toleranceAfter: CMTime,
                       completionHandler: @escaping @Sendable (Bool) -> Void) {
        guard toleranceBefore == .zero, toleranceAfter == .zero else {
            super.seek(to: time, toleranceBefore: toleranceBefore,
                       toleranceAfter: toleranceAfter, completionHandler: completionHandler)
            return
        }
        switch exactSeek {
        case .works:
            super.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero,
                       completionHandler: completionHandler)
        case .fails:
            completionHandler(false)
        case .isSlow:
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                self.exactSeek = .works
                self.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero,
                          completionHandler: completionHandler)
            }
        }
    }
}

// Real (silent, 10s) files "a", "b" and "c"; "gone" has no file.
@MainActor
private struct Rig {
    let dir: URL
    let inner = SpyPlayer()
    let history = RecordingHistory()
    let player: AVDoghouseAudioPlayer

    init() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 80_000))
        buffer.frameLength = buffer.frameCapacity
        try #require(buffer.floatChannelData)[0].update(repeating: 0, count: Int(buffer.frameLength))
        var files: [String: URL] = [:]
        for name in ["a", "b", "c"] {
            let url = dir.appendingPathComponent("\(name).wav")
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
            files[name] = url
        }
        let catalog = TrackCatalog(serverURL: "", authHeaderValue: "local")
        catalog.setLocalTracks(FakeLocalTracks(files))
        inner.isMuted = true
        player = AVDoghouseAudioPlayer(trackFinder: catalog,
                                       historyWriter: history,
                                       stallGrace: .milliseconds(50),
                                       player: inner)
    }

    func end() {
        player.clearQueue()
        try? FileManager.default.removeItem(at: dir)
    }

    var head: String? { player.takeHandoff()?.tracks.first }
    var isPlaying: Bool { inner.timeControlStatus == .playing }

    func wait(until done: () -> Bool) async throws {
        for _ in 0..<200 where !done() {
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private func handoff(_ tracks: [String], at position: TimeInterval,
                     paused: Bool = false) -> QueueHandoff {
    QueueHandoff(tracks: tracks, position: position, isPaused: paused)
}

@MainActor
struct AVDoghouseHandoffTests {
    @Test(arguments: [true, false])
    func playbackBeginsAtThePosition(prepared: Bool) async throws {
        let rig = try Rig()
        defer { rig.end() }
        // the phone is already playing something else
        rig.player.play(sha1Hash: "c")
        try await rig.wait { rig.isPlaying }
        if prepared { await rig.player.prepareHandoff(sha1Hash: "a") }
        rig.inner.playedFrom = []

        rig.player.startHandoff(handoff(["a", "gone", "b"], at: 1.5))
        #expect(abs(try #require(rig.player.playingTrackPosition) - 1.5) < 0.1)
        try await rig.wait {
            if rig.isPlaying {
                #expect(CMTimeGetSeconds(rig.inner.currentTime()) >= 1.499)
            }
            return rig.isPlaying
        }

        #expect(rig.isPlaying)
        let first = try #require(rig.inner.playedFrom.first)
        #expect(abs(first - 1.5) < 0.1)
        #expect(rig.inner.playedFrom.allSatisfy { $0 >= 1.499 })
        #expect(rig.inner.tolerantSeeks == 0)
        #expect(rig.head == "a")
        #expect(rig.player.trackQueue == ["gone", "b"])
        #expect(rig.history.all.isEmpty)
    }

    @Test func preparingAloneChangesNothing() async throws {
        let rig = try Rig()
        defer { rig.end() }
        rig.player.isPaused = true
        rig.player.play(sha1Hash: "c")
        rig.player.play(sha1Hash: "b")
        let item = rig.inner.items().first

        await rig.player.prepareHandoff(sha1Hash: "a")

        #expect(rig.player.preparedHandoffHash == "a")
        #expect(rig.inner.items() == item.map { [$0] })
        #expect(rig.player.trackQueue == ["b"])
        #expect(rig.player.isPaused)

        await rig.player.prepareHandoff(sha1Hash: "b")
        #expect(rig.player.preparedHandoffHash == "b")
        rig.player.cancelHandoff()
        #expect(rig.player.preparedHandoffHash == nil)
    }

    @Test func aPausedHandoffStaysPausedAndResumesAtItsPosition() async throws {
        let rig = try Rig()
        defer { rig.end() }

        rig.player.startHandoff(handoff(["a", "b"], at: 3, paused: true))
        try await Task.sleep(for: .milliseconds(500))

        #expect(rig.player.isPaused)
        #expect(rig.inner.playedFrom.isEmpty)
        #expect(rig.player.takeHandoff() == handoff(["a", "b"], at: 3, paused: true))

        rig.player.resume()
        try await rig.wait { rig.isPlaying }

        #expect(rig.isPlaying)
        #expect(rig.inner.playedFrom.allSatisfy { $0 >= 2.999 })
        #expect(try #require(rig.player.playingTrackPosition) < 4)
        #expect(rig.inner.tolerantSeeks == 0)
    }

    @Test func takingReportsWhatIsPlayingAndLeavesItAlone() async throws {
        let rig = try Rig()
        defer { rig.end() }
        #expect(rig.player.takeHandoff() == nil)
        rig.player.startHandoff(handoff(["a", "b", "c"], at: 2))
        try await rig.wait { rig.isPlaying }

        let taken = try #require(rig.player.takeHandoff())

        #expect(taken.tracks == ["a", "b", "c"])
        #expect((2..<3).contains(taken.position))
        #expect(!taken.isPaused)
        #expect(rig.isPlaying)
        #expect(rig.history.all.isEmpty)
    }

    // a first track with no URL now is held, with its position
    @Test(arguments: [true, false])
    func aHeldTrackIsTakenWithItsPosition(paused: Bool) throws {
        let rig = try Rig()
        defer { rig.end() }

        rig.player.startHandoff(handoff(["gone", "b"], at: 4, paused: paused))

        #expect(rig.player.playbackProblem == .serverUnreachable)
        #expect(rig.inner.items().isEmpty)
        #expect(rig.player.takeHandoff() == handoff(["gone", "b"], at: 4, paused: true))
        // and whether it was to play is kept for when the URL is back
        #expect(rig.player.suspendAutomaticResume() == !paused)
    }

    @Test func theQueueAdvancesAtTheEndOfTheMovedTrack() async throws {
        let rig = try Rig()
        defer { rig.end() }

        rig.player.startHandoff(handoff(["a", "b"], at: 9.5))
        try await rig.wait { rig.head == "b" && rig.isPlaying }

        #expect(rig.head == "b")
        #expect(rig.isPlaying)
        #expect(rig.history.all == ["play a"])
    }

    @Test func aFailedExactSeekStillPlays() async throws {
        let rig = try Rig()
        defer { rig.end() }
        rig.inner.exactSeek = .fails

        rig.player.startHandoff(handoff(["a"], at: 1.5))
        try await rig.wait { rig.isPlaying }

        #expect(rig.isPlaying)
        #expect(rig.inner.tolerantSeeks == 1)
    }

    @Test func waitingForTheSeekIsNotAStall() async throws {
        let rig = try Rig()
        defer { rig.end() }
        rig.inner.exactSeek = .isSlow

        rig.player.startHandoff(handoff(["a"], at: 1.5))
        try await Task.sleep(for: .milliseconds(600))

        #expect(rig.inner.playedFrom.isEmpty)
        #expect(rig.player.stallRetries == 0)
        #expect(!rig.player.isPaused)
        #expect(rig.player.playingTrackPosition == 1.5)

        try await rig.wait { rig.isPlaying }
        #expect(rig.isPlaying)
        #expect(rig.inner.playedFrom.allSatisfy { $0 >= 1.499 })
    }
}
