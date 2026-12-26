import AVFoundation
import Foundation
import Testing
import os
@testable import DJukeboxCommon

private struct FileTrack: AudioTrackType {
    let SHA1: String
    var Credit: String { "credit" }
    var Title: String { SHA1 }
    var timeInterval: Double? { nil }
}

// Every hash resolves to the same one-second file.
private struct OneFileTrackFinder: TrackFinderType {
    let url: URL
    func track(forHash sha1Hash: String) -> (AudioTrackType, URL)? { (FileTrack(SHA1: sha1Hash), url) }
    func audioTrack(forHash sha1Hash: String) -> AudioTrackType? { FileTrack(SHA1: sha1Hash) }
}

private final class RecordingHistoryWriter: HistoryWriterType {
    private let played = OSAllocatedUnfairLock(initialState: [String]())
    var plays: [String] { played.withLock { $0 } }
    func writePlay(of sha1: String, at date: Date) throws { played.withLock { $0.append(sha1) } }
    func writeSkip(of sha1: String, at date: Date) throws {}
}

private struct NoOutput: Error {}

// The engine renders offline, so these need no audio hardware: time passes for
// the player only when a test renders.
private struct Rig {
    let url: URL
    let history = RecordingHistoryWriter()
    let player: MacAudioPlayer
    let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!

    // The file is silent unless `tone` is set, for tests that read the meter.
    init(tone: Bool = false) throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("djukebox-\(UUID().uuidString).caf")
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)!
        buffer.frameLength = 44_100
        if tone {
            for channel in 0..<Int(format.channelCount) {
                buffer.floatChannelData![channel].update(repeating: 0.5, count: 44_100)
            }
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        player = MacAudioPlayer(trackFinder: OneFileTrackFinder(url: url), historyWriter: history)
        try player.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
    }

    func settle() {
        player.dispatchQueue.sync {}
    }

    func render(chunks: Int) throws {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        for _ in 0..<chunks {
            try player.dispatchQueue.sync {
                if player.engine.isRunning {
                    _ = try player.engine.renderOffline(4096, to: buffer)
                }
            }
            // completion callbacks arrive on the engine's own thread
            Thread.sleep(forTimeInterval: 0.002)
        }
    }

    func renderUntilPlayed(_ count: Int) throws {
        for _ in 0..<500 where history.plays.count < count {
            try render(chunks: 1)
        }
        settle()
    }

    // What the hardware does: the engine stops, then says why.
    func changeOutput() {
        player.dispatchQueue.sync {
            player.engine.stop()
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange,
                                            object: player.engine)
        }
        settle()
    }

    func failEngineStarts(_ fail: Bool) {
        player.dispatchQueue.sync {
            player.startEngine = { engine in
                if fail { throw NoOutput() }
                try engine.start()
            }
        }
    }

    func cleanUp() {
        player.dispatchQueue.sync { player.engine.stop() }
        try? FileManager.default.removeItem(at: url)
    }
}

@Suite(.serialized) struct MacAudioPlayerOutputTests {
    @Test func playbackContinuesAfterAConfigurationChange() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hash: "a")
        rig.player.play(sha1Hash: "b")
        rig.settle()
        try rig.render(chunks: 2)
        Thread.sleep(forTimeInterval: 0.3)

        rig.changeOutput()

        #expect(rig.player.engine.isRunning)
        #expect(!rig.player.isPaused)
        #expect(rig.player.playingTrack?.SHA1 == "a")
        #expect(rig.history.plays == [])
        // it carries on from where it was, not from the start
        #expect(try #require(rig.player.playingTrackPosition) >= 0.25)

        try rig.renderUntilPlayed(2)
        #expect(rig.history.plays == ["a", "b"])
        #expect(!rig.player.isPlaying)
    }

    @Test func positionIsKeptWhilePaused() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hash: "a")
        rig.settle()
        try rig.render(chunks: 4)

        rig.player.pause()
        rig.settle()
        let position = try #require(rig.player.playingTrackPosition)
        #expect(position > 0)

        try rig.render(chunks: 2)
        #expect(rig.player.playingTrackPosition == position)
    }

    // nothing renders here, so the player node's own clock stands still
    @Test func positionIsReadFromTheClockWhilePlaying() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hash: "a")
        rig.settle()
        try rig.render(chunks: 1)
        Thread.sleep(forTimeInterval: 0.3)

        #expect(try #require(rig.player.playingTrackPosition) >= 0.3)
    }

    @Test func aConfigurationChangeWhilePausedClearsTheMeter() throws {
        let rig = try Rig(tone: true)
        defer { rig.cleanUp() }
        rig.player.play(sha1Hash: "a")
        rig.settle()
        // the tap is called some time after the audio is rendered
        for _ in 0..<200 where rig.player.outputLevels.left == 0 {
            try rig.render(chunks: 1)
        }
        #expect(rig.player.outputLevels.left > 0)
        rig.player.pause()
        rig.settle()

        rig.changeOutput()
        // long enough for a tap call still in flight to land
        Thread.sleep(forTimeInterval: 0.1)

        #expect(rig.player.outputLevels.left == 0)
        #expect(rig.player.outputLevels.right == 0)
    }

    // the audio queue is held so the track start and pause() are both pending
    @Test func pauseAfterAQueuedPlayStaysPaused() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.dispatchQueue.suspend()
        rig.player.play(sha1Hash: "a")
        rig.player.pause()
        rig.player.dispatchQueue.resume()
        rig.settle()

        #expect(rig.player.isPaused)
        #expect(rig.player.playingTrack?.SHA1 == "a")
        let position = try #require(rig.player.playingTrackPosition)
        try rig.render(chunks: 4)
        #expect(rig.player.playingTrackPosition == position)
    }

    @Test func pauseAfterAQueuedSkipStaysPaused() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hashes: ["a", "b"])
        rig.settle()
        try rig.render(chunks: 2)

        rig.player.dispatchQueue.suspend()
        rig.player.skip()
        rig.player.pause()
        rig.player.dispatchQueue.resume()
        rig.settle()

        #expect(rig.player.isPaused)
        #expect(rig.player.playingTrack?.SHA1 == "b")
        let position = try #require(rig.player.playingTrackPosition)
        try rig.render(chunks: 4)
        #expect(rig.player.playingTrackPosition == position)
    }

    @Test func resumeAfterAQueuedPauseStaysResumed() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hash: "a")
        rig.settle()

        rig.player.dispatchQueue.suspend()
        rig.player.pause()
        rig.player.resume()
        rig.player.dispatchQueue.resume()
        rig.settle()

        #expect(!rig.player.isPaused)
        try rig.renderUntilPlayed(1)
        #expect(rig.history.plays == ["a"])
    }

    @Test func aConfigurationChangeWhilePausedStaysPausedUntilResumed() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hash: "a")
        rig.settle()
        try rig.render(chunks: 4)
        rig.player.pause()
        rig.settle()
        let position = rig.player.playingTrackPosition

        rig.changeOutput()

        #expect(rig.player.isPaused)
        #expect(!rig.player.engine.isRunning)
        #expect(rig.player.playingTrackPosition == position)

        rig.player.resume()
        rig.settle()
        try rig.renderUntilPlayed(1)
        #expect(rig.history.plays == ["a"])
    }

    @Test func anEngineStartFailureKeepsTheQueue() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.failEngineStarts(true)

        rig.player.play(sha1Hash: "a")
        rig.player.play(sha1Hash: "b")
        rig.settle()
        rig.settle()

        #expect(rig.player.trackQueue == ["a", "b"])
        #expect(rig.player.playingTrack == nil)
        #expect(!rig.player.isPlaying)

        rig.failEngineStarts(false)
        rig.player.resume()
        rig.settle()
        #expect(rig.player.playingTrack?.SHA1 == "a")
        #expect(rig.player.trackQueue == ["b"])
    }

    @Test func aFailedRestartPausesOnTheSameTrack() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hash: "a")
        rig.player.play(sha1Hash: "b")
        rig.settle()
        try rig.render(chunks: 2)
        rig.failEngineStarts(true)

        rig.changeOutput()

        #expect(rig.player.isPaused)
        #expect(rig.player.playingTrack?.SHA1 == "a")
        #expect(rig.player.trackQueue == ["b"])
        #expect(rig.player.playingTrackPosition != nil)

        rig.failEngineStarts(false)
        rig.player.resume()
        rig.settle()
        try rig.renderUntilPlayed(2)
        #expect(rig.history.plays == ["a", "b"])
    }

    @Test func skippingByHashSkipsOnlyThePlayingTrack() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hashes: ["a", "b", "c"])

        #expect(!rig.player.skip(sha1Hash: "b"))
        #expect(!rig.player.stopPlaying(sha1Hash: "b", atIndex: -1))
        #expect(rig.player.playingTrack?.SHA1 == "a")
        #expect(rig.player.trackQueue == ["b", "c"])

        #expect(rig.player.skip(sha1Hash: "a"))
        #expect(rig.player.playingTrack?.SHA1 == "b")
        #expect(rig.player.trackQueue == ["c"])
    }

    @Test func removingAtAStaleIndexDoesNothing() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hashes: ["a", "b", "c"])
        rig.settle()

        #expect(!rig.player.stopPlaying(sha1Hash: "c", atIndex: 0))
        #expect(!rig.player.stopPlaying(sha1Hash: "c", atIndex: 2))
        #expect(rig.player.trackQueue == ["b", "c"])
        #expect(rig.player.stopPlaying(sha1Hash: "c", atIndex: 1))
        #expect(rig.player.trackQueue == ["b"])
    }

    // with no output, clients show the queue head as the current track
    @Test func skippingWithNothingPlayingDropsTheNamedHead() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.failEngineStarts(true)
        rig.player.play(sha1Hashes: ["a", "b"])
        rig.settle()

        #expect(!rig.player.skip(sha1Hash: "b"))
        #expect(rig.player.skip(sha1Hash: "a"))
        #expect(rig.player.trackQueue == ["b"])
    }
}
