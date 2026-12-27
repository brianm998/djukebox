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

// "gone..." has no file, "bad..." one that can't be opened; every other hash is
// the same short silent file.
private struct SomeFilesTrackFinder: TrackFinderType {
    let url: URL
    func track(forHash sha1Hash: String) -> (AudioTrackType, URL)? {
        if sha1Hash.hasPrefix("gone") { return nil }
        let file = sha1Hash.hasPrefix("bad") ? URL(fileURLWithPath: "/nonexistent/x.mp3") : url
        return (FileTrack(SHA1: sha1Hash), file)
    }
    func audioTrack(forHash sha1Hash: String) -> AudioTrackType? { FileTrack(SHA1: sha1Hash) }
}

private final class PlayHistory: HistoryWriterType {
    private let played = OSAllocatedUnfairLock(initialState: [String]())
    var plays: [String] { played.withLock { $0 } }
    func writePlay(of sha1: String, at date: Date) throws { played.withLock { $0.append(sha1) } }
    func writeSkip(of sha1: String, at date: Date) throws {}
}

// Stands in for the server's pick: the hashes it was given, in order, then nil.
private final class Picks: Sendable {
    private let state: OSAllocatedUnfairLock<(left: [String], asked: Int)>
    init(_ hashes: [String]) { state = OSAllocatedUnfairLock(initialState: (hashes, 0)) }
    var asked: Int { state.withLock { $0.asked } }
    func next() -> String? {
        state.withLock {
            $0.asked += 1
            return $0.left.isEmpty ? nil : $0.left.removeFirst()
        }
    }
}

// Renders offline, so no audio hardware is needed.
private struct Rig {
    let url: URL
    let history = PlayHistory()
    let picks: Picks
    let player: MacAudioPlayer
    let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!

    // no picks is what Play Forever being off looks like
    init(picks hashes: [String] = []) throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("djukebox-\(UUID().uuidString).caf")
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192)!
        buffer.frameLength = 8192
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            try file.write(from: buffer)
        }
        let picks = Picks(hashes)
        self.picks = picks
        player = MacAudioPlayer(trackFinder: SomeFilesTrackFinder(url: url), historyWriter: history,
                                pickWhenRunOut: { picks.next() })
        try player.engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
    }

    // a dropped track is followed up by another block on the audio queue
    func settle() {
        for _ in 0..<20 { player.dispatchQueue.sync {} }
    }

    func renderUntilPlayed(_ count: Int) throws {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        for _ in 0..<500 where history.plays.count < count {
            try player.dispatchQueue.sync {
                if player.engine.isRunning {
                    _ = try player.engine.renderOffline(4096, to: buffer)
                }
            }
            // completion callbacks arrive on the engine's own thread
            Thread.sleep(forTimeInterval: 0.002)
        }
        settle()
    }

    func cleanUp() {
        player.dispatchQueue.sync { player.engine.stop() }
        try? FileManager.default.removeItem(at: url)
    }
}

@Suite(.serialized) struct MacAudioPlayerPlayForeverTests {
    @Test func theLastTrackEndingOrBeingSkippedStartsAPick() throws {
        let rig = try Rig(picks: ["p", "q"])
        defer { rig.cleanUp() }
        rig.player.play(sha1Hash: "a")
        rig.settle()
        try rig.renderUntilPlayed(1)
        #expect(rig.player.playingTrack?.SHA1 == "p")

        rig.player.skip()
        rig.settle()
        #expect(rig.player.playingTrack?.SHA1 == "q")
    }

    @Test func nothingFollowsWhenOff() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.play(sha1Hashes: ["a", "b"])
        rig.settle()
        try rig.renderUntilPlayed(1)
        rig.player.skip()
        rig.settle()
        #expect(rig.player.playingTrack == nil)
        #expect(!rig.player.isPlaying)
        #expect(rig.player.trackQueue == [])
    }

    @Test func queuedTracksAllPlayBeforeAnyPick() throws {
        let rig = try Rig(picks: ["p"])
        defer { rig.cleanUp() }
        rig.player.play(sha1Hashes: ["a", "b", "c"])
        rig.settle()
        try rig.renderUntilPlayed(2)
        #expect(rig.picks.asked == 0)
        try rig.renderUntilPlayed(4)
        #expect(rig.history.plays == ["a", "b", "c", "p"])
    }

    @Test func resumeWithAnEmptyQueueStartsAPick() throws {
        let rig = try Rig(picks: ["p"])
        defer { rig.cleanUp() }
        rig.player.resume()
        rig.settle()
        #expect(rig.player.playingTrack?.SHA1 == "p")
    }

    @Test func resumeWithAnEmptyQueueDoesNothingWhenOff() throws {
        let rig = try Rig()
        defer { rig.cleanUp() }
        rig.player.resume()
        rig.settle()
        #expect(rig.player.playingTrack == nil)
        #expect(!rig.player.engine.isRunning)
    }

    @Test func anOutputChangeStartsNothingOnAnIdlePlayer() throws {
        let rig = try Rig(picks: ["p"])
        defer { rig.cleanUp() }
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange,
                                        object: rig.player.engine)
        rig.settle()
        #expect(rig.picks.asked == 0)
        #expect(rig.player.playingTrack == nil)
    }

    @Test func threeUnopenablePicksStopThePlayerUntilPlay() throws {
        let rig = try Rig(picks: ["bad1", "gone2", "bad3", "bad4", "gone5", "bad6", "p"])
        defer { rig.cleanUp() }
        rig.player.resume()
        rig.settle()
        #expect(rig.picks.asked == 3)
        #expect(rig.player.playingTrack == nil)
        #expect(rig.player.trackQueue == [])

        rig.player.resume()
        rig.settle()
        #expect(rig.picks.asked == 6)

        rig.player.resume()
        rig.settle()
        #expect(rig.player.playingTrack?.SHA1 == "p")
    }

    @Test func aTrackStartingCountsTheFailedPicksFromZeroAgain() throws {
        let rig = try Rig(picks: ["bad1", "bad2", "p", "bad3", "bad4", "bad5", "q"])
        defer { rig.cleanUp() }
        rig.player.resume()
        rig.settle()
        #expect(rig.player.playingTrack?.SHA1 == "p")

        rig.player.skip()
        rig.settle()
        #expect(rig.picks.asked == 6)
        #expect(rig.player.playingTrack == nil)
    }

    @Test func anUnopenableLastQueuedTrackIsFollowedByAPick() throws {
        let rig = try Rig(picks: ["p"])
        defer { rig.cleanUp() }
        rig.player.play(sha1Hash: "bad")
        rig.settle()
        #expect(rig.player.playingTrack?.SHA1 == "p")
    }
}
