import Foundation
import DJukeboxCommon

// What audio-session interruptions (calls, Siri, navigation prompts), a lost
// output route and a media services reset do to playback.
// NowPlayingCoordinator observes the notifications and calls this; it is kept free of AVAudioSession so it can be tested on macOS.
//
// Only the LOCAL queue is concerned: with the remote queue the server makes the
// sound, not the phone.
@MainActor
final class PlaybackInterruptions {

    // weak, like NowPlayingCoordinator's: Client owns the fetcher
    private weak var trackFetcher: TrackFetcher?

    // set when an interruption paused local playback, so only that gets resumed
    private var wasPlayingBeforeInterruption = false

    init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }

    // the on-device player, which can be stopped on a track and waiting to retry
    private var doghouse: AVDoghouseAudioPlayer? {
        (trackFetcher?.queues[.local] as? AsyncAudioPlayer)?.player as? AVDoghouseAudioPlayer
    }

    func began() async {
        // no retry may start playing during the interruption
        if doghouse?.suspendAutomaticResume() == true {
            wasPlayingBeforeInterruption = true
        }
        doghouse?.interruptionBegan()
        if await pauseLocalIfPlaying() {
            wasPlayingBeforeInterruption = true
        }
    }

    func ended(shouldResume: Bool) async {
        doghouse?.interruptionEnded()
        let resume = shouldResume && wasPlayingBeforeInterruption
        wasPlayingBeforeInterruption = false
        guard resume, let local = trackFetcher?.queues[.local] else { return }
        // still held: play once the server answers, rather than try it now
        if doghouse?.restoreAutomaticResume() == true { return }
        do {
            _ = try await local.resumePlaying()
        } catch {
            Log.e("could not resume after interruption: \(error)")
        }
        trackFetcher?.refreshQueue()
    }

    func outputDeviceRemoved() async {
        // an interruption ending after this must not start the speaker either
        cancelResume()
        doghouse?.outputRouteLost()
        _ = await pauseLocalIfPlaying()
    }

    // the players made before the reset are dead
    func mediaServicesReset() {
        doghouse?.rebuildPlayer()
        trackFetcher?.refreshQueue()
    }

    // the user played or paused, so the end of the interruption must not override it
    func cancelResume() {
        wasPlayingBeforeInterruption = false
        _ = doghouse?.suspendAutomaticResume()
    }

    // something else resumed local playback, so there is nothing left for the
    // end of the interruption to do (and a later user pause must stick)
    func playbackDidChange() {
        if trackFetcher?.queues[.local]?.isPaused == false {
            cancelResume()
        }
    }

    // returns true if the local queue was playing and has now been paused
    private func pauseLocalIfPlaying() async -> Bool {
        guard let local = trackFetcher?.queues[.local] as? AsyncAudioPlayer,
              local.player.playingTrack != nil,
              !local.isPaused // pausing a paused local player would resume it
        else { return false }
        do {
            _ = try await local.pausePlaying()
        } catch {
            Log.e("could not pause local playback: \(error)")
            return false
        }
        trackFetcher?.refreshQueue()
        return true
    }
}
