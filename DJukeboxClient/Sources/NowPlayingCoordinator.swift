#if os(iOS)
import AVFoundation
import Foundation
import MediaPlayer
import UIKit
import DJukeboxCommon

// Connects playback to the iOS system: the lock screen / Control Center "Now
// Playing" info, the remote (lock screen, headphone button, car) commands, and
// the audio-session interruption, route-change and media services reset
// notifications.
//
// TrackFetcher calls refresh() whenever what it displays changes; what the
// commands do is in RemoteCommandHandler. This is the only observer of
// those notifications; what they do to playback is in PlaybackInterruptions.
//
// This deliberately never calls AVAudioSession.setActive: doing so from the
// playback path broke offline playback before.
// Lets the app play audio in the background. Set at launch, and again after the
// system restarts its media server.
public enum PlaybackAudioSession {
    public static func setCategory() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
        } catch {
            Log.e("Failed to set the audio session category and mode: \(error.localizedDescription)")
        }
    }
}

@MainActor
public final class NowPlayingCoordinator {

    // The command center and info center are process-wide, but a new Client (and
    // so a new coordinator) is built on every scan/reconnect: the newest one
    // owns them.
    private static weak var current: NowPlayingCoordinator?

    // weak: TrackFetcher only points back weakly too, Client owns this object
    weak var trackFetcher: TrackFetcher?

    private let interruptions: PlaybackInterruptions

    private var interruptionTask: Task<Void, Never>?
    private var routeChangeTask: Task<Void, Never>?
    private var mediaResetTask: Task<Void, Never>?

    private let commands: RemoteCommandHandler

    init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
        let interruptions = PlaybackInterruptions(trackFetcher: trackFetcher)
        self.interruptions = interruptions
        self.commands = RemoteCommandHandler(trackFetcher: trackFetcher, interruptions: interruptions)
        Self.current = self
        commands.register(on: .shared())
        observeInterruptions()
        observeRouteChanges()
        observeMediaServicesReset()
        refresh()
    }

    deinit {
        interruptionTask?.cancel()
        routeChangeTask?.cancel()
        mediaResetTask?.cancel()
    }

    // MARK: - Now Playing info

    // SplashIcon is the app icon bundled as a regular image in the iOS app.
    private static let placeholderArtwork: MPMediaItemArtwork? = {
        guard let image = UIImage(named: "SplashIcon") else { return nil }
        return MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }()

    func refresh() {
        interruptions.playbackDidChange()

        guard Self.current === self else { return }

        let center = MPNowPlayingInfoCenter.default()
        commands.refresh(.shared())

        guard let trackFetcher, let track = commands.localTrack else {
            center.nowPlayingInfo = nil
            center.playbackState = .stopped
            return
        }

        let paused = commands.isActiveQueuePaused

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.Title,
            MPMediaItemPropertyArtist: track.Artist,
            MPNowPlayingInfoPropertyPlaybackRate: paused ? 0.0 : 1.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        // Prefer embedded artwork from downloaded tracks when available.
        let artKey = TrackArtwork.key(artist: track.Artist, album: track.Album)
        if let art = loadedArtwork, art.key == artKey {
            info[MPMediaItemPropertyArtwork] = art.artwork
        } else {
            info[MPMediaItemPropertyArtwork] = Self.placeholderArtwork
            loadArtwork(for: track, key: artKey)
        }
        if let queue = trackFetcher.playingQueue?.nowPlayingPosition {
            info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = queue.index
            info[MPNowPlayingInfoPropertyPlaybackQueueCount] = queue.count
        }
        if let album = track.Album {
            info[MPMediaItemPropertyAlbumTitle] = album
        }
        if let duration = track.timeInterval ?? trackFetcher.playingQueue?.playingTrackDuration,
           duration.isFinite
        {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        // never hand the system a non-finite elapsed time
        let position = trackFetcher.progressBarLevel?.level
          ?? trackFetcher.audioPlayer.player?.playingTrackPosition
          ?? 0
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = position.isFinite ? position : 0

        center.nowPlayingInfo = info
        center.playbackState = paused ? .paused : .playing
    }

    private var loadedArtwork: (key: String, artwork: MPMediaItemArtwork)?
    private var artworkLoadKey: String?

    private func loadArtwork(for track: AudioTrack, key: String) {
        guard artworkLoadKey != key,
              let url = trackFetcher?.localFileURL(forHash: track.SHA1)
        else { return }
        artworkLoadKey = key
        let sha1 = track.SHA1
        Task { [weak self] in
            let data = await TrackArtwork.shared.artwork(forKey: key, fileURLs: [url])
            guard let self else { return }
            self.artworkLoadKey = nil
            guard let data, let image = UIImage(data: data),
                  self.trackFetcher?.currentTrack?.SHA1 == sha1
            else { return }
            self.loadedArtwork = (key, MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image })
            self.refresh()
        }
    }

    // Called when the owning Client is retired (ServerBrowser shuts the old client
    // down before building its replacement): drop this coordinator's command
    // targets and Now Playing info, so a stale handler never lingers and the
    // replacement registers the only set. A coordinator that is no longer the
    // current one leaves the newer one's registration alone.
    func retire() {
        interruptionTask?.cancel()
        routeChangeTask?.cancel()
        mediaResetTask?.cancel()
        commands.retire()
        guard Self.current === self else { return }
        Self.current = nil
        commands.unregister(from: .shared())
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
    }

    // MARK: - interruptions and route changes

    private func observeInterruptions() {
        let events = NotificationCenter.default
          .notifications(named: AVAudioSession.interruptionNotification)
          .compactMap { note -> (type: UInt, options: UInt)? in
              guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
              else { return nil }
              let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
              let began = type == AVAudioSession.InterruptionType.began.rawValue
              PlaybackLog.shared.record("interruption \(began ? "began" : "ended") "
                                        + "options=\(options ?? 0)")
              return (type, options ?? 0)
          }
        interruptionTask = Task { [weak self] in
            for await event in events {
                switch AVAudioSession.InterruptionType(rawValue: event.type) {
                case .began:
                    await self?.interruptions.began()
                case .ended:
                    let options = AVAudioSession.InterruptionOptions(rawValue: event.options)
                    await self?.interruptions.ended(shouldResume: options.contains(.shouldResume))
                default:
                    break
                }
            }
        }
    }

    private func observeMediaServicesReset() {
        let resets = NotificationCenter.default
          .notifications(named: AVAudioSession.mediaServicesWereResetNotification)
          .map { _ in PlaybackLog.shared.record("media services were reset") }
        mediaResetTask = Task { [weak self] in
            for await _ in resets {
                PlaybackAudioSession.setCategory()
                self?.interruptions.mediaServicesReset()
            }
        }
    }

    private nonisolated static func name(ofRouteChange value: UInt?) -> String {
        guard let value, let reason = AVAudioSession.RouteChangeReason(rawValue: value)
        else { return "none" }
        switch reason {
        case .unknown: return "unknown"
        case .newDeviceAvailable: return "newDeviceAvailable"
        case .oldDeviceUnavailable: return "oldDeviceUnavailable"
        case .categoryChange: return "categoryChange"
        case .override: return "override"
        case .wakeFromSleep: return "wakeFromSleep"
        case .noSuitableRouteForCategory: return "noSuitableRouteForCategory"
        case .routeConfigurationChange: return "routeConfigurationChange"
        @unknown default: return String(value)
        }
    }

    private func observeRouteChanges() {
        let reasons = NotificationCenter.default
          .notifications(named: AVAudioSession.routeChangeNotification)
          .compactMap { note -> UInt? in
              let reason = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
              // port types only: a port's name is the device's name
              let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
                .map(\.portType.rawValue).joined(separator: ",")
              PlaybackLog.shared.record("route change reason=\(Self.name(ofRouteChange: reason)) "
                                        + "outputs=\(outputs)")
              return reason
          }
        routeChangeTask = Task { [weak self] in
            for await reason in reasons {
                // e.g. headphones unplugged: don't carry on out of the speaker
                if AVAudioSession.RouteChangeReason(rawValue: reason) == .oldDeviceUnavailable {
                    await self?.interruptions.outputDeviceRemoved()
                }
            }
        }
    }
}
#endif

extension PlayingQueue {
    // Played tracks leave the queue. Its first entry is always the current
    // track, even when the same song is queued again later.
    var nowPlayingPosition: (index: Int, count: Int)? {
        tracks.isEmpty ? nil : (0, tracks.count)
    }
}
