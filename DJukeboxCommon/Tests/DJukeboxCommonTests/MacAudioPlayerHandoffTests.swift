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

private let sampleRate = 44_100.0
private let seconds = 3.0

// "unreadable" has no file on disk and "hidden" no metadata; every other hash
// is the same three-second ramp.
private struct RampTrackFinder: TrackFinderType {
    let url: URL
    func track(forHash sha1Hash: String) -> (AudioTrackType, URL)? {
        let file = sha1Hash == "unreadable" ? url.appendingPathExtension("missing") : url
        return (FileTrack(SHA1: sha1Hash), file)
    }
    func audioTrack(forHash sha1Hash: String) -> AudioTrackType? {
        sha1Hash == "hidden" ? nil : FileTrack(SHA1: sha1Hash)
    }
}

private final class History: HistoryWriterType {
    private let state = OSAllocatedUnfairLock(initialState: (plays: [String](), skips: [String]()))
    var plays: [String] { state.withLock { $0.plays } }
    var skips: [String] { state.withLock { $0.skips } }
    func writePlay(of sha1: String, at date: Date) throws { state.withLock { $0.plays.append(sha1) } }
    func writeSkip(of sha1: String, at date: Date) throws { state.withLock { $0.skips.append(sha1) } }
}

private struct NoOutput: Error {}

// Renders offline: no audio hardware, and time passes only when a test renders.
private struct Rig {
    let url: URL
    let history = History()
    let player: MacAudioPlayer
    let retries = OSAllocatedUnfairLock(initialState: 0)
    let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!

    // The sample at second t is t / 6, so the output says where it is playing.
    init() throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("djukebox-\(UUID().uuidString).caf")
        let frames = Int(sampleRate * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<Int(format.channelCount) {
            for i in 0..<frames {
                buffer.floatChannelData![channel][i] = Float(i) / Float(frames) * 0.5
            }
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        player = MacAudioPlayer(trackFinder: RampTrackFinder(url: url), historyWriter: history)
        try player.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        player.scheduleRetry = { [retries] _, _, _ in retries.withLock { $0 += 1 } }
    }

    func settle() {
        player.dispatchQueue.sync {}
    }

    // The last sample rendered, 0 if the engine is stopped.
    @discardableResult
    func render(chunks: Int = 1) throws -> Float {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var last: Float = 0
        for _ in 0..<chunks {
            try player.dispatchQueue.sync {
                if player.engine.isRunning {
                    _ = try player.engine.renderOffline(4096, to: buffer)
                    last = buffer.floatChannelData![0][Int(buffer.frameLength) - 1]
                }
            }
            // completion callbacks arrive on the engine's own thread
            Thread.sleep(forTimeInterval: 0.002)
        }
        return last
    }

    // Where in the file the output has got to after rendering one chunk.
    func renderedPosition() throws -> Double {
        Double(try render()) * 2 * seconds
    }

    func failEngineStarts(_ fail: Bool) {
        player.dispatchQueue.sync {
            player.startEngine = { engine in
                if fail { throw NoOutput() }
                try engine.start()
            }
        }
    }

    func stopEngine() {
        player.dispatchQueue.sync { player.engine.stop() }
    }

    var isRunning: Bool { player.dispatchQueue.sync { player.engine.isRunning } }

    func cleanUp() {
        player.dispatchQueue.sync { player.engine.stop() }
        try? FileManager.default.removeItem(at: url)
    }
}

private func handoff(_ tracks: [String], at position: TimeInterval = 0,
                     paused: Bool = false) -> QueueHandoff {
    QueueHandoff(tracks: tracks, position: position, isPaused: paused)
}

@Suite(.serialized) struct MacAudioPlayerHandoffTests {
    @Test func aReplacedQueueStartsAtItsPositionAndAdvances() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }

        try rig.player.replaceQueue(with: handoff(["a", "b"], at: 1.5), expecting: [])

        let chunk = 4096 / sampleRate
        #expect(abs(try rig.renderedPosition() - chunk - 1.5) < 0.05)
        var chunks = 1
        while rig.history.plays.isEmpty && chunks < 100 {
            try rig.render()
            chunks += 1
        }
        rig.settle()
        #expect(abs(Double(chunks) * chunk - 1.5) < 0.2)
        #expect(rig.history.plays == ["a"])
        #expect(rig.player.playingTrack?.SHA1 == "b")
        #expect(rig.history.skips == [])
    }

    @Test func aPausedHandoffIsSilentUntilResumed() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hash: "old")
        rig.settle()
        try rig.render(chunks: 2)

        try rig.player.replaceQueue(with: handoff(["a"], at: 1.5, paused: true), expecting: ["old"])

        #expect(try rig.render(chunks: 4) == 0)
        #expect(rig.player.isPaused)
        #expect(rig.player.playingTrack?.SHA1 == "a")
        #expect(rig.player.playingTrackPosition == 1.5)

        rig.player.resume()
        rig.settle()
        #expect(abs(try rig.renderedPosition() - 4096 / sampleRate - 1.5) < 0.05)
        #expect(rig.history.plays == [])
        #expect(rig.history.skips == [])
    }

    @Test func takingReturnsWhatWasHeldAndWritesNoHistory() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hashes: ["a", "b", "c"])
        rig.settle()
        try rig.render(chunks: 8)
        rig.player.pause()
        rig.settle()
        let position = try #require(rig.player.playingTrackPosition)

        let taken = try rig.player.takeQueue(ifHead: "a")

        #expect(taken == handoff(["a", "b", "c"], at: position, paused: true))
        #expect(position > 0)
        #expect(rig.player.playingTrack == nil)
        #expect(rig.player.trackQueue == [])
        #expect(!rig.player.isPlaying)
        #expect(!rig.player.isPaused)
        #expect(try rig.render(chunks: 4) == 0)
        rig.settle()
        #expect(rig.history.plays == [])
        #expect(rig.history.skips == [])
    }

    @Test func takingFromAStrandedQueueStartsAtItsHead() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.failEngineStarts(true)
        // retry at once, until the player gives up and keeps the queue
        rig.player.dispatchQueue.sync {
            rig.player.scheduleRetry = { queue, _, work in queue.async(execute: work) }
        }
        rig.player.play(sha1Hashes: ["c", "d"])
        for _ in 0...rig.player.retryDelays.count + 1 { rig.settle() }
        #expect(rig.player.playingTrack == nil)
        #expect(rig.player.trackQueue == ["c", "d"])

        let taken = try rig.player.takeQueue(ifHead: "c")

        #expect(taken.tracks == ["c", "d"])
        #expect(taken.position == 0)
        #expect(rig.player.trackQueue == [])
    }

    @Test func takeThenReplaceGivesBackTheSameQueue() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        try rig.player.replaceQueue(with: handoff(["a", "b"], at: 1.25, paused: true), expecting: [])

        let taken = try rig.player.takeQueue(ifHead: nil)
        try rig.player.replaceQueue(with: taken, expecting: [])

        #expect(try rig.player.takeQueue(ifHead: "a") == handoff(["a", "b"], at: 1.25, paused: true))
    }

    @Test func aPositionOutsideTheTrackWritesNoHistory() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }

        try rig.player.replaceQueue(with: handoff(["a", "b"], at: seconds, paused: true), expecting: [])
        #expect(rig.player.playingTrack?.SHA1 == "b")
        #expect(rig.player.playingTrackPosition == 0)
        #expect(rig.player.trackQueue == [])

        for position in [-2, .nan, .infinity] as [TimeInterval] {
            try rig.player.replaceQueue(with: handoff(["a"], at: position, paused: true),
                                        expecting: rig.player.playingTrack.map { [$0.SHA1] } ?? [])
            #expect(rig.player.playingTrack?.SHA1 == "a")
            #expect(rig.player.playingTrackPosition == 0)
        }

        try rig.player.replaceQueue(with: handoff(["b"], at: 1e300), expecting: ["a"])
        #expect(rig.player.playingTrack == nil)
        #expect(!rig.player.isPlaying)
        #expect(rig.history.plays == [])
        #expect(rig.history.skips == [])
    }

    @Test func aStaleExpectationChangesNothing() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hashes: ["b", "hidden", "c"])
        rig.settle()

        #expect(throws: QueueHandoffError.queueChanged) { try rig.player.takeQueue(ifHead: "c") }
        for expecting in [[], ["b"], ["c", "b"], ["b", "c", "d"]] {
            #expect(throws: QueueHandoffError.queueChanged) {
                try rig.player.replaceQueue(with: handoff(["x"]), expecting: expecting)
            }
        }
        #expect(rig.player.playingTrack?.SHA1 == "b")
        #expect(rig.player.trackQueue == ["hidden", "c"])

        // "a" has finished since the caller looked
        try rig.player.replaceQueue(with: handoff(["x", "y"]), expecting: ["a", "b", "c"])
        #expect(rig.player.playingTrack?.SHA1 == "x")
        #expect(rig.player.trackQueue == ["y"])
        #expect(rig.history.skips == [])
    }

    @Test func anUnreadableFirstFileLeavesThePlayerAlone() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hashes: ["a", "b"])
        rig.settle()
        try rig.render(chunks: 2)

        #expect(throws: QueueHandoffError.unreadableTrack("unreadable")) {
            try rig.player.replaceQueue(with: handoff(["unreadable", "x"]), expecting: ["a", "b"])
        }

        #expect(rig.player.playingTrack?.SHA1 == "a")
        #expect(rig.player.trackQueue == ["b"])
        #expect(!rig.player.isPaused)
        #expect(try rig.renderedPosition() > 0.2)
    }

    @Test func anEngineStartFailureLeavesThePlayerAlone() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hashes: ["a", "b"])
        rig.settle()
        try rig.render(chunks: 8)
        rig.player.pause()
        rig.settle()
        let position = try #require(rig.player.playingTrackPosition)
        rig.stopEngine()
        rig.failEngineStarts(true)

        #expect(throws: QueueHandoffError.outputUnavailable) {
            try rig.player.replaceQueue(with: handoff(["x"], at: 2), expecting: ["a", "b"])
        }

        #expect(rig.player.playingTrack?.SHA1 == "a")
        #expect(rig.player.trackQueue == ["b"])
        #expect(rig.player.playingTrackPosition == position)
        #expect(rig.player.isPaused)
        #expect(rig.retries.withLock { $0 } == 0)
        #expect(!rig.isRunning)

        rig.failEngineStarts(false)
        rig.player.resume()
        rig.settle()
        #expect(abs(try rig.renderedPosition() - 4096 / sampleRate - position) < 0.05)
    }

    @Test func anEngineStartFailureLeavesAnIdlePlayerIdle() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.failEngineStarts(true)

        #expect(throws: QueueHandoffError.outputUnavailable) {
            try rig.player.replaceQueue(with: handoff(["a"]), expecting: [])
        }

        #expect(rig.player.playingTrack == nil)
        #expect(rig.player.trackQueue == [])
        #expect(!rig.player.isPlaying)
        #expect(rig.retries.withLock { $0 } == 0)
    }
}
