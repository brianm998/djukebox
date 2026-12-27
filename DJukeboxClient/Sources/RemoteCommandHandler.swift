import Foundation
import MediaPlayer
import os
import DJukeboxCommon

// What the remote (lock screen, headphone button, car) commands do.
// NowPlayingCoordinator owns this; it is kept apart from that iOS-only class so
// it can be tested on macOS.
@MainActor
final class RemoteCommandHandler {

    enum Command: Sendable {
        case play, pause, togglePlayPause, nextTrack
    }

    // weak, like NowPlayingCoordinator's: Client owns the fetcher
    private weak var trackFetcher: TrackFetcher?

    private let interruptions: PlaybackInterruptions

    // Whether there is a player and a current track to act on, kept by refresh()
    // so a command handler (which MediaPlayer may call off the main actor) can
    // answer .commandFailed at once instead of claiming success for nothing.
    private let canHandleCommands = OSAllocatedUnfairLock(initialState: false)

    private let playbackLog: PlaybackLog

    init(trackFetcher: TrackFetcher, interruptions: PlaybackInterruptions,
         playbackLog: PlaybackLog = .shared)
    {
        self.playbackLog = playbackLog
        self.trackFetcher = trackFetcher
        self.interruptions = interruptions
    }

    // The track the phone itself is playing. In server mode the phone makes no
    // sound, so the system panel would only show a silent session (0:00, play
    // glyph) above the Live Activity: treat the remote queue like "nothing
    // playing".
    var localTrack: AudioTrack? {
        guard let trackFetcher, trackFetcher.queueType == .local else { return nil }
        return trackFetcher.currentTrack
    }

    var isActiveQueuePaused: Bool {
        guard let trackFetcher else { return true }
        switch trackFetcher.queueType {
        case .local:
            return trackFetcher.queues[.local]?.isPaused ?? true
        case .remote:
            // the playing queue carries the server's state
            return trackFetcher.playingQueue?.isPaused ?? true
        }
    }

    // MARK: - the command center

    func register(on center: MPRemoteCommandCenter) {
        register(center.playCommand, as: .play)
        register(center.pauseCommand, as: .pause)
        register(center.togglePlayPauseCommand, as: .togglePlayPause)
        register(center.nextTrackCommand, as: .nextTrack)
        // no previous track or seeking: the queues can't do either
        for unsupported in [center.previousTrackCommand,
                            center.seekBackwardCommand,
                            center.seekForwardCommand,
                            center.skipBackwardCommand,
                            center.skipForwardCommand,
                            center.changePlaybackPositionCommand] as [MPRemoteCommand]
        {
            unsupported.removeTarget(nil)
            unsupported.isEnabled = false
        }
    }

    // Enable the commands only while there is something for them to act on.
    func refresh(_ center: MPRemoteCommandCenter) {
        let hasTrack = localTrack != nil
        let hasPlayer = trackFetcher?.audioPlayer.player != nil
        canHandleCommands.withLock { $0 = hasTrack && hasPlayer }
        for command in supportedCommands(of: center) { command.isEnabled = hasTrack }
    }

    // Refuse every command from now on.
    func retire() {
        canHandleCommands.withLock { $0 = false }
    }

    func unregister(from center: MPRemoteCommandCenter) {
        for command in supportedCommands(of: center) {
            command.removeTarget(nil)
            command.isEnabled = false
        }
    }

    private func supportedCommands(of center: MPRemoteCommandCenter) -> [MPRemoteCommand] {
        [center.playCommand, center.pauseCommand,
         center.togglePlayPauseCommand, center.nextTrackCommand]
    }

    private func register(_ remoteCommand: MPRemoteCommand, as command: Command) {
        remoteCommand.removeTarget(nil) // drop any previous coordinator's handler
        remoteCommand.isEnabled = true
        // @Sendable: MediaPlayer does not promise to call this on the main actor
        remoteCommand.addTarget { @Sendable [weak self] _ in
            self?.handle(command) ?? .commandFailed
        }
    }

    // MARK: - commands

    // Answers MediaPlayer at once and carries the command out afterwards.
    nonisolated func handle(_ command: Command) -> MPRemoteCommandHandlerStatus {
        guard canHandleCommands.withLock({ $0 }) else { return .commandFailed }
        Task { @MainActor in
            await self.perform(command)
        }
        return .success
    }

    func perform(_ command: Command) async {
        playbackLog.record("remote command \(command)")
        guard let trackFetcher,
              let player = trackFetcher.audioPlayer.player
        else { return }

        do {
            switch command {
            case .play:
                interruptions.cancelResume()
                _ = try await player.resumePlaying()
            case .pause:
                interruptions.cancelResume()
                // guarded: pausing the local player twice would resume it
                if !isActiveQueuePaused {
                    _ = try await player.pausePlaying()
                }
            case .togglePlayPause:
                await perform(isActiveQueuePaused ? .play : .pause)
                return
            case .nextTrack:
                guard let track = trackFetcher.currentTrack else { return }
                // index -1 means "the playing track", which skips it on both queues
                _ = try await player.stopPlayingTrack(withHash: track.SHA1, atIndex: -1)
            }
        } catch {
            trackFetcher.report("The remote control command failed", error)
        }
        trackFetcher.refreshQueue()
    }
}
