import Foundation
import Testing
@testable import DJukeboxCommon

// A class made afresh for every lookup, so a track change frees the old one.
private final class HeapTrack: AudioTrackType {
    let SHA1: String
    let Title: String
    var Credit: String { "credit" }
    var timeInterval: Double? { nil }

    init(hash: String) {
        SHA1 = hash
        Title = "a title too long to be stored inline: " + hash
    }
}

// Every track resolves, but its file does not exist: the player takes it as the
// playing track, fails to open it and moves on, without touching audio hardware.
private struct MissingFileTrackFinder: TrackFinderType {
    func track(forHash sha1Hash: String) -> (AudioTrackType, URL)? {
        (HeapTrack(hash: sha1Hash), URL(fileURLWithPath: "/nonexistent/\(sha1Hash).mp3"))
    }
    func audioTrack(forHash sha1Hash: String) -> AudioTrackType? { HeapTrack(hash: sha1Hash) }
}

private struct SilentHistoryWriter: HistoryWriterType {
    func writePlay(of sha1: String, at date: Date) throws {}
    func writeSkip(of sha1: String, at date: Date) throws {}
}

// Only proves anything under Thread Sanitizer, which ci.yml runs this package with.
@Suite struct MacAudioPlayerConcurrencyTests {
    @Test func concurrentReadsWhileTracksAdvance() {
        let player = MacAudioPlayer(trackFinder: MissingFileTrackFinder(),
                                    historyWriter: SilentHistoryWriter())

        // iteration 0 changes tracks; the others read until it has finished
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.concurrentPerform(iterations: 4) { worker in
            if worker == 0 {
                for i in 0..<500 {
                    player.play(sha1Hash: "track number \(i)")
                    if i % 7 == 0 { player.pause() }
                    if i % 11 == 0 { player.resume() }
                    if i % 13 == 0 { player.skip() }
                    if i % 17 == 0 { player.shuffleQueue() }
                }
                while !player.trackQueue.isEmpty || player.isPlaying {
                    player.dispatchQueue.sync {}
                }
                for _ in 0..<3 { done.signal() }
            } else {
                while done.wait(timeout: .now()) == .timedOut {
                    _ = player.playingTrack?.Title
                    _ = player.playingTrackDuration
                    _ = player.playingTrackPosition
                    _ = player.isPaused
                    _ = player.isPlaying
                    let state = player.playbackState
                    _ = state.playingTrack?.SHA1
                }
            }
        }

        #expect(!player.isPlaying)
        #expect(player.trackQueue == [])
        #expect(player.playingTrack == nil)
    }
}
