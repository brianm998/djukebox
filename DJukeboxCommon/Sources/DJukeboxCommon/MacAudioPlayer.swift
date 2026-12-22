import Foundation
import AVFoundation
import Dispatch
import os

// @unchecked Sendable: a process-wide singleton audio player, used from the serial
// audio dispatch queue and, concurrently, from the server's request and streaming
// threads. Everything those other threads can read or write (the pending queue,
// the playing track and its duration, the playing and paused flags) lives in
// `State` behind `stateLock`, and is handed out as copies. The remaining stored
// vars (the current file, the play generation, the meter tap flag) are private and
// only touched on the dispatch queue. The playback position is not stored here:
// it is asked of the player node.
//
// Playback runs through an AVAudioEngine graph — playerNode -> eq -> mainMixer —
// rather than a bare AVAudioPlayer, because AVAudioPlayer.volume is clamped to
// 0...1 (it can only attenuate). The AVAudioUnitEQ's globalGain accepts up to
// +24 dB, which is what lets us actually make quiet tracks louder. The per-track
// gain is supplied by the injected `volumeSource` (backed by the database) and
// applied the moment a track starts.
public final class MacAudioPlayer: AudioPlayerType, @unchecked Sendable {
    let dispatchQueue = DispatchQueue(label: "djukebox-audio-player")

    private struct State: Sendable {
        var trackQueue: [String] = []
        var playingTrack: AudioTrackType?
        var playingTrackDuration: TimeInterval?
        var isPlaying = false
        var isPaused = false
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    public internal(set) var isPlaying: Bool {
        get { stateLock.withLock { $0.isPlaying } }
        set { stateLock.withLock { $0.isPlaying = newValue } }
    }

    public var trackQueue: [String] {
        stateLock.withLock { $0.trackQueue }
    }

    public var playingTrack: AudioTrackType? {
        stateLock.withLock { $0.playingTrack }
    }

    // The total duration, in seconds, of the sound associated with the audio player.
    public var playingTrackDuration: TimeInterval? {
        stateLock.withLock { $0.playingTrackDuration }
    }

    // One copy of the whole state, so its parts agree with each other.
    public var playbackState: PlaybackState {
        stateLock.withLock {
            PlaybackState(isPaused: $0.isPaused,
                          playingTrack: $0.playingTrack,
                          playingTrackDuration: $0.playingTrackDuration,
                          trackQueue: $0.trackQueue)
        }
    }

    // The playback point, in seconds, within the timeline of the sound currently
    // playing. The player node's sample clock is reset (via stop()) at the start
    // of every track, so this is a per-track offset, and it freezes across pause.
    public var playingTrackPosition: TimeInterval? {
        get {
            guard playingTrack != nil,
                  let nodeTime = playerNode.lastRenderTime,
                  let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
                  playerTime.sampleRate > 0
            else { return nil }
            return Double(playerTime.sampleTime) / playerTime.sampleRate
        }
        set(newValue) {
            Log.w("seeking is unimplemented")
        }
    }

    public var isPaused: Bool {
        get { stateLock.withLock { $0.isPaused } }
        set { stateLock.withLock { $0.isPaused = newValue } }
    }

    let trackFinder: TrackFinderType

    let historyWriter: HistoryWriterType

    // Supplies the per-track gain (dB) to apply. Injected so this shared type
    // stays independent of the server's database. nil => everything at unity.
    let volumeSource: VolumeAdjustmentSource?

    // The audio graph, created once and reused across tracks.
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let eq = AVAudioUnitEQ(numberOfBands: 0)   // globalGain only

    // The file currently scheduled on the player node (nil when nothing plays).
    private var audioFile: AVAudioFile?

    // MARK: - output metering (VU meter)

    // Per-channel output loudness (linear, 0...1), updated by a read-only tap on
    // the main mixer and read by the /levels route. An exponential moving average
    // (see `measure`) keeps a ~150 ms window so a client polling a few times a
    // second still sees a representative recent level. Behind an unfair lock: the
    // tap writes it on the realtime audio thread, the Vapor thread pool reads it.
    private let meterLevels = OSAllocatedUnfairLock(initialState: (left: Float(0), right: Float(0)))

    // The tap is installed lazily the first time the engine starts, when the mixer
    // has negotiated a real output format (installing against a 0-channel format
    // at init time would fail).
    private var didInstallMeterTap = false

    // Current per-channel output loudness for the VU meter. macOS taps its own
    // mixer, so metering is always available here (0 = nothing playing).
    public var outputLevels: AudioLevels {
        let (l, r) = meterLevels.withLock { $0 }
        return AudioLevels(left: l, right: r, available: true)
    }

    // Bumped on every track start; the scheduled-file completion callback captures
    // its generation and only advances the queue if it still matches, so a skip()
    // (or a rapid next-track) can't be double-counted by a stale callback.
    private var playGeneration = 0

    public init(trackFinder: TrackFinderType,
                historyWriter: HistoryWriterType,
                volumeSource: VolumeAdjustmentSource? = nil) {
        self.trackFinder = trackFinder
        self.historyWriter = historyWriter
        self.volumeSource = volumeSource
        engine.attach(playerNode)
        engine.attach(eq)
    }

    public func clearQueue() {
        stateLock.withLock { $0.trackQueue = [] }
    }

    // Both indexes must be inside the queue and `fromIndex` must hold `track`: the
    // caller's list can be stale, since the queue advances underneath it.
    public func move(track: AudioTrackType, fromIndex: Int, toIndex: Int) -> Bool {
        let hash = track.SHA1
        return stateLock.withLock { state in
            guard state.trackQueue.indices.contains(fromIndex),
                  state.trackQueue.indices.contains(toIndex),
                  state.trackQueue[fromIndex] == hash
            else { return false }
            state.trackQueue.remove(at: fromIndex)
            state.trackQueue.insert(hash, at: toIndex)
            return true
        }
    }

    fileprivate func playingDone() {
        if let track = self.playingTrack {
            do {
                try historyWriter.writePlay(of: track.SHA1, at: Date())
            } catch {
                Log.e("coudn't write history: \(error)")
            }
        }

        clearPlayingTrack()
        Log.d("calling serviceQueue from playingDone()")
        self.serviceQueue()
    }

    // must be called on dispatchQueue
    private func clearPlayingTrack() {
        stateLock.withLock {
            $0.playingTrack = nil
            $0.playingTrackDuration = nil
            $0.isPlaying = false
        }
        audioFile = nil
    }

    public func stopPlaying(sha1Hash: String, atIndex index: Int) {
        Log.d("should stop playing \(sha1Hash) trackQueue.count \(trackQueue.count)");
        stateLock.withLock { state in
            for (trackIndex, hash) in state.trackQueue.enumerated() {
                Log.d("index \(trackIndex) hash \(sha1Hash)")
                if hash == sha1Hash,
                   index == trackIndex
                {
                    Log.d("index \(index) needs to be removed")
                    state.trackQueue.remove(at: index)
                }
            }
        }
    }

    public func play(sha1Hash: String) {
        // XXX look up this hash beforehand, and throw error if not found?
        stateLock.withLock { $0.trackQueue.append(sha1Hash) }
        Log.d("calling serviceQueue from play")
        // AVAudioEngine graph mutation is not thread-safe: funnel every engine /
        // node operation through the serial dispatchQueue (the completion callback
        // dispatches here too), so the graph is only ever touched from one thread.
        dispatchQueue.async { [weak self] in self?.serviceQueue() }
    }

    public func play(sha1Hashes: [String]) {
        // one locked append, so another request can't land in the middle
        stateLock.withLock { $0.trackQueue.append(contentsOf: sha1Hashes) }
        dispatchQueue.async { [weak self] in self?.serviceQueue() }
    }

    // skips the currently playing song, removing it from the playlist
    public func skip() {
        dispatchQueue.async { [weak self] in
            guard let self else { return }
            if let track = self.playingTrack {
                do {
                    try self.historyWriter.writeSkip(of: track.SHA1, at: Date())
                } catch {
                    Log.d("coudn't write history: \(error)")
                }
                // keep skipped songs out of history (track these?)
                self.stateLock.withLock { $0.playingTrack = nil }
            }
            // invalidate any in-flight completion callback before stopping the node
            self.playGeneration &+= 1
            self.playerNode.stop()
            self.playingDone()
        }
    }

    public func pause() {
        Log.d("calling pause")
        isPaused = true
        dispatchQueue.async { [weak self] in self?.playerNode.pause() }
    }

    public func resume() {
        isPaused = false
        dispatchQueue.async { [weak self] in
            // With no file loaded nothing is connected to the engine, and starting
            // it raises an Objective-C exception that Swift cannot catch.
            guard let self, self.audioFile != nil else { return }
            if !self.engine.isRunning {
                do {
                    try self.engine.start()
                } catch {
                    // play() on a stopped engine raises too
                    Log.e("couldn't start the audio engine: \(error)")
                    return
                }
            }
            self.playerNode.play()
        }
    }

    // must be called on dispatchQueue (see play()/skip()/the completion callback)
    fileprivate func serviceQueue() {
        guard let nextTrackHash = stateLock.withLock({ state -> String? in
            guard !state.isPlaying, !state.trackQueue.isEmpty else { return nil }
            return state.trackQueue.removeFirst()
        }) else { return }
        guard let (_, url) = trackFinder.track(forHash: nextTrackHash) else {
            Log.e("no file for queued track \(nextTrackHash), dropping it")
            dispatchQueue.async { [weak self] in self?.serviceQueue() }
            return
        }
        let track = trackFinder.audioTrack(forHash: nextTrackHash)
        stateLock.withLock {
            $0.playingTrack = track
            $0.isPlaying = true
        }
        do {
            Log.d("about to play \(url)")
            let file = try AVAudioFile(forReading: url)

            // resolve and apply this track's gain (track > album > artist).
            // globalGain is in dB and clamped by AVAudioUnitEQ to -96...24.
            let gainDB = volumeSource?.gainDecibels(forHash: nextTrackHash) ?? 0
            eq.globalGain = Float(max(-96, min(24, gainDB)))
            if gainDB != 0 { Log.d("applying \(gainDB) dB gain to \(nextTrackHash)") }

            // (re)wire the graph for this file's format, then make sure the
            // engine is running. Reset the node first so its sample clock —
            // which drives playingTrackPosition — starts at 0 for this track.
            playerNode.stop()
            let format = file.processingFormat
            engine.connect(playerNode, to: eq, format: format)
            engine.connect(eq, to: engine.mainMixerNode, format: format)
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }

            // now that the mixer has a real output format, attach the VU tap
            installMeterTapIfNeeded()

            self.audioFile = file
            let duration = Double(file.length) / file.processingFormat.sampleRate
            stateLock.withLock {
                $0.playingTrackDuration = duration
                $0.isPaused = false
            }

            let generation = self.playGeneration
            playerNode.scheduleFile(file, at: nil, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                guard let self else { return }
                self.dispatchQueue.async {
                    // .dataPlayedBack only fires on genuine end-of-track (pause
                    // suspends rendering, it does not "play back" the data), so
                    // the generation counter alone is the right guard: a stale
                    // callback after skip() / next-track has a bumped generation.
                    // We must NOT gate on isPaused — a completion racing with a
                    // just-issued pause would otherwise be swallowed and stall
                    // the queue forever.
                    guard generation == self.playGeneration else { return }
                    Log.d("scheduled file finished; advancing queue")
                    self.playingDone()
                }
            }
            playerNode.play()
            Log.d("player playing \(playerNode.isPlaying)")
        } catch {
            Log.e("error \(error)")
            // don't wedge the queue on a bad file — drop it and try the next one
            clearPlayingTrack()
            // go on to the next queued track, or it would sit there until
            // something else called play()
            dispatchQueue.async { [weak self] in self?.serviceQueue() }
        }
    }

    public func shuffleQueue() {
        stateLock.withLock { $0.trackQueue.shuffle() }
    }

    // Install the read-only metering tap on the main mixer once. The mixer output
    // is post-EQ, so the measured level reflects the per-track + master gain the
    // listener actually hears. The tap runs on the realtime audio thread; it only
    // touches `meterLevels` (behind its lock), never the engine graph.
    private func installMeterTapIfNeeded() {
        guard !didInstallMeterTap else { return }
        let mixer = engine.mainMixerNode
        let format = mixer.outputFormat(forBus: 0)
        guard format.channelCount > 0 else { return }   // retry on a later track
        didInstallMeterTap = true
        mixer.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.measure(buffer)
        }
    }

    // Compute per-channel RMS for one buffer and fold it into the moving average.
    // When the node is paused/idle the engine keeps delivering silent buffers, so
    // the average decays to zero on its own — the meter goes dark without any
    // explicit reset. Runs on the realtime audio thread: no allocations, no locks
    // beyond the single guarded write.
    private func measure(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        let channelCount = Int(buffer.format.channelCount)

        func rms(_ ch: Int) -> Float {
            let p = channels[ch]
            var sum: Float = 0
            var i = 0
            while i < frames { let s = p[i]; sum += s * s; i += 1 }
            return (sum / Float(frames)).squareRoot()
        }

        let l = rms(0)
        let r = channelCount > 1 ? rms(1) : l
        let a: Float = 0.3   // ~150 ms window at this buffer size / sample rate
        meterLevels.withLock {
            $0.left  = $0.left  * (1 - a) + l * a
            $0.right = $0.right * (1 - a) + r * a
        }
    }

    // Live "audition": change the currently-playing track's gain right now. The
    // EQ's globalGain can be updated mid-playback, so this takes effect immediately
    // (unlike the persisted adjustment, which the next serviceQueue applies). The
    // next track start overwrites it with that track's saved gain.
    public func setLivePlaybackGain(decibels: Double) {
        dispatchQueue.async { [weak self] in
            self?.eq.globalGain = Float(max(-96, min(24, decibels)))
        }
    }
}
