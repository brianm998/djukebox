import Combine
import Foundation
import os
import DJukeboxCommon

// Drives the vacuum-tube VU meter. A display-rate timer on the main run loop
// samples the current per-channel loudness — from the local playback tap
// (AudioLevelMeter) when THIS device is decoding the audio, or from levels pushed
// over the server's /stream socket (fed in via ingestRemoteLevels) when the server
// is the one playing (remote queue) — trailing-averages it over ~0.5 s to kill
// flicker, maps it onto a perceptual 0...1 scale, and publishes values the tube
// view animates.
//
// @MainActor: the timer fires on the main run loop and every @Published mutation
// happens there; it also reads TrackFetcher's @MainActor state directly (F30).
// The only cross-thread state (the pushed remote levels) lives behind a lock, so
// ingestRemoteLevels can still be called from the stream socket's receive side.
@MainActor
public final class AudioLevelMonitor: ObservableObject {
    // Smoothed, normalized per-channel levels in 0...1 for the view (0 = tube at
    // rest / grey, 1 = fully lit golden-orange).
    @Published public private(set) var left: Double = 0
    @Published public private(set) var right: Double = 0

    private let localMeter: AudioLevelMeter
    private weak var trackFetcher: TrackFetcher?

    // Latest levels pushed from the server (remote mode). Written from the stream
    // socket's receive thread (via ingestRemoteLevels), read on the main thread.
    private let remoteLevels = OSAllocatedUnfairLock(initialState: AudioLevels.unavailable)

    // display sampling + trailing-average window (~0.5 s of samples)
    private let sampleHz = 30.0
    private let windowSize = 15                     // 0.5 s * 30 Hz
    private var leftRing: [Double]
    private var rightRing: [Double]
    private var ringIndex = 0

    // Task, unlike Timer, is Sendable, so deinit can cancel it directly with no
    // nonisolated(unsafe) escape hatch needed.
    private var tickTask: Task<Void, Never>?
    // restarts the loop when the watched queue starts playing
    private var queueObserver: AnyCancellable?

    var isRunning: Bool { tickTask != nil }

    public init(localMeter: AudioLevelMeter, trackFetcher: TrackFetcher?) {
        self.localMeter = localMeter
        self.trackFetcher = trackFetcher
        self.leftRing = Array(repeating: 0, count: windowSize)
        self.rightRing = Array(repeating: 0, count: windowSize)
        queueObserver = trackFetcher?.playingQueueUpdates.sink { [weak self] queue in
            guard Self.isPlaying(queue) else { return }
            MainActor.assumeIsolated { self?.start() }
        }
    }

    deinit { tickTask?.cancel() }

    // Called from the stream socket (any thread) with the latest pushed levels.
    public func ingestRemoteLevels(_ levels: AudioLevels) {
        remoteLevels.withLock { $0 = levels }
    }

    // Does nothing if the loop is already running. It stops by itself once
    // nothing is playing and the tubes are at rest.
    public func start() {
        guard tickTask == nil else { return }
        let intervalMillis = Int(1000 / sampleHz)
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(intervalMillis))
                guard !Task.isCancelled else { return }
                guard let self, self.tick() else { return }
            }
        }
    }

    private static func isPlaying(_ queue: PlayingQueue?) -> Bool {
        guard let queue else { return false }
        return !queue.isPaused && !queue.tracks.isEmpty
    }

    // False when the loop has nothing left to do.
    private func tick() -> Bool {
        let isRemote = (trackFetcher?.queueType == .remote)
        // ServerAudioPlayer.isPaused is a cache the server pushes never update,
        // so only the on-device player is asked directly
        let playing = Self.isPlaying(trackFetcher?.playingQueue)
            && (isRemote || trackFetcher?.audioPlayer.isPaused == false)

        var rawLeft = 0.0
        var rawRight = 0.0

        if !playing {
            // feed silence so the average decays smoothly to rest
        } else if isRemote {
            let remote = remoteLevels.withLock { $0 }
            if remote.available {
                rawLeft = Double(remote.left)
                rawRight = Double(remote.right)
            }
        } else {
            let (l, r) = localMeter.drain()
            rawLeft = Double(l)
            rawRight = Double(r)
        }

        // trailing average over the last ~0.5 s
        leftRing[ringIndex] = rawLeft
        rightRing[ringIndex] = rawRight
        ringIndex = (ringIndex + 1) % windowSize
        let avgLeft = leftRing.reduce(0, +) / Double(windowSize)
        let avgRight = rightRing.reduce(0, +) / Double(windowSize)

        let newLeft = normalize(avgLeft)
        let newRight = normalize(avgRight)

        if !playing && leftRing.allSatisfy({ $0 == 0 }) && rightRing.allSatisfy({ $0 == 0 }) {
            if left != 0 { left = 0 }
            if right != 0 { right = 0 }
            tickTask = nil
            return false
        }

        // don't republish (and re-render SwiftUI) when idle and unchanged
        let eps = 0.004
        if abs(newLeft - left) > eps || abs(newRight - right) > eps {
            left = newLeft
            right = newRight
        }
        return true
    }

    // Map a linear amplitude onto a perceptual 0...1 via a dB window, so quiet
    // passages stay dim and loud ones drive the filament bright, with a usable
    // spread in between. Silence clamps to 0 (tube at rest).
    private func normalize(_ linear: Double) -> Double {
        guard linear > 0.00003 else { return 0 }
        let db = 20 * log10(linear)          // <= 0 dBFS
        let floorDB = -45.0
        let n = (db - floorDB) / (0 - floorDB)
        return min(1, max(0, n))
    }
}
