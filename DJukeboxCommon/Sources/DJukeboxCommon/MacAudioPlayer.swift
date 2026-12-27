import Foundation
import AVFoundation
import Dispatch
import os

// @unchecked Sendable: a process-wide singleton audio player, used from the serial
// audio dispatch queue and, concurrently, from the server's request and streaming
// threads. Everything those other threads can read or write (the pending queue,
// the playing track and its duration, the playing and paused flags) lives in
// `State` behind `stateLock`, and is handed out as copies. The remaining stored
// vars (the current file, the play and retry generations, the engine check, the
// meter tap and reschedule flags) are only touched on the dispatch queue. So is the engine graph: other threads
// read the playback position from a wall clock in `State`, which the dispatch
// queue anchors to the player node.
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
        // where in the file the segment on the player node starts
        var segmentStart: TimeInterval = 0
        // the position when the clock was last started or stopped
        var anchorPosition: TimeInterval = 0
        // when the clock was last started; nil while it is stopped
        var anchorInstant: SuspendingClock.Instant?

        // The last anchored position, plus the time the clock has run since.
        var clockPosition: TimeInterval {
            guard let anchorInstant else { return anchorPosition }
            let elapsed = anchorInstant.duration(to: .now).components
            let position = anchorPosition + Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            return min(position, playingTrackDuration ?? position)
        }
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
    // playing. It stays where it was across a pause.
    public var playingTrackPosition: TimeInterval? {
        get {
            stateLock.withLock { $0.playingTrack == nil ? nil : $0.clockPosition }
        }
        set(newValue) {
            Log.w("seeking is unimplemented")
        }
    }

    // must be called on dispatchQueue. The player node's sample clock is reset
    // (via stop()) before each segment is scheduled. nil while the node is paused or the engine is stopped, or before
    // the node has rendered.
    private func nodePosition(segmentStart: TimeInterval) -> TimeInterval? {
        // a node that has not rendered yet can report a time with neither field
        // valid, and playerTime(forNodeTime:) raises on it
        guard let nodeTime = playerNode.lastRenderTime,
              nodeTime.isSampleTimeValid || nodeTime.isHostTimeValid,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
              playerTime.sampleRate > 0
        else { return nil }
        return max(0, segmentStart + Double(playerTime.sampleTime) / playerTime.sampleRate)
    }

    // must be called on dispatchQueue. Stops the position clock where it is now.
    private func holdPosition() {
        let segmentStart = stateLock.withLock { $0.segmentStart }
        let live = nodePosition(segmentStart: segmentStart)
        stateLock.withLock {
            guard $0.anchorInstant != nil else { return }
            $0.anchorPosition = live ?? $0.clockPosition
            $0.anchorInstant = nil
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
    let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let eq = AVAudioUnitEQ(numberOfBands: 0)   // globalGain only

    // Asked, on dispatchQueue, for a track to play when there is nothing left
    // to play; nil from it (Play Forever is off) leaves the player idle. It must
    // not call anything that does dispatchQueue.sync.
    private let pickWhenRunOut: (@Sendable () -> String?)?
    // The last pick, until it starts or is dropped.
    private var pickedTrack: String?
    // Picks in a row that could not be opened. At the limit nothing more is
    // picked, or an unmounted music drive would run through the whole library.
    private var failedPicks = 0
    private let failedPickLimit = 3

    // The file of the playing track (nil when nothing plays).
    private var audioFile: AVAudioFile?

    // Set when the player node no longer holds the rest of `audioFile`, so it
    // has to be scheduled again before it can play.
    private var needsReschedule = false

    // Replaced by tests to make the engine fail to start.
    var startEngine: (AVAudioEngine) throws -> Void = { try $0.start() }

    // An output that was just switched to may not be ready yet, so a failed
    // start is tried again after each of these delays, in seconds.
    let retryDelays: [TimeInterval] = [0.25, 0.5, 1, 2, 4]

    // Replaced by tests to run the retries themselves.
    var scheduleRetry: (DispatchQueue, TimeInterval, @escaping @Sendable () -> Void) -> Void = {
        $0.asyncAfter(deadline: .now() + $1, execute: $2)
    }
    private var retryPending = false
    // Bumped to cancel a pending retry: a stale one does nothing.
    private var retryGeneration = 0
    // The hash of the current track until it first starts to play.
    private var unstartedTrack: String?

    // How often to look for an engine that stopped without saying so.
    var healthCheckInterval: TimeInterval = 1
    private var healthCheck: DispatchSourceTimer?
    var isCheckingEngine: Bool { healthCheck != nil }

    private var configurationObserver: NSObjectProtocol?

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
                volumeSource: VolumeAdjustmentSource? = nil,
                pickWhenRunOut: (@Sendable () -> String?)? = nil) {
        self.trackFinder = trackFinder
        self.historyWriter = historyWriter
        self.volumeSource = volumeSource
        self.pickWhenRunOut = pickWhenRunOut
        engine.attach(playerNode)
        engine.attach(eq)
        // The engine stops itself when the output hardware changes (headphones,
        // HDMI, AirPlay), and stays stopped until it is restarted.
        // Callbacks from AVFAudio's own threads must never hold a strong
        // reference to the player: see startPlayback's completion handler.
        let queue = dispatchQueue
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            queue.async { [weak self] in self?.configurationChanged() }
        }
    }

    deinit {
        healthCheck?.cancel()
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
    }

    // Must not be called on dispatchQueue.
    public func clearQueue() {
        dispatchQueue.sync {
            stateLock.withLock { $0.trackQueue = [] }
            // a track whose start is still being retried goes with the queue; one
            // that has been playing is left to be restarted
            if retryPending, unstartedTrack != nil {
                clearPlayingTrack()
            }
        }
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
        pickIfRunOut()
    }

    // must be called on dispatchQueue. Plays a pick when nothing plays and
    // nothing is queued. Not part of serviceQueue(), which an audio output change
    // also calls: that must not start an idle player.
    private func pickIfRunOut() {
        guard let pickWhenRunOut, failedPicks < failedPickLimit,
              stateLock.withLock({ $0.playingTrack == nil && $0.trackQueue.isEmpty }),
              let hash = pickWhenRunOut()
        else { return }
        // a track queued while the pick was being made goes first
        let queued = stateLock.withLock { state in
            guard state.trackQueue.isEmpty else { return false }
            state.trackQueue.append(hash)
            return true
        }
        if queued { pickedTrack = hash }
        serviceQueue()
    }

    // must be called on dispatchQueue. A track that can't be opened is gone:
    // go on to the next one, which would otherwise sit there until something
    // else called play().
    private func dropped(_ hash: String) {
        if hash == pickedTrack {
            pickedTrack = nil
            failedPicks += 1
            if failedPicks == failedPickLimit {
                Log.e("\(failedPickLimit) picked tracks in a row could not be opened, not picking any more")
            }
        }
        dispatchQueue.async { [weak self] in
            self?.serviceQueue()
            self?.pickIfRunOut()
        }
    }

    // must be called on dispatchQueue
    private func clearPlayingTrack() {
        cancelRetry()
        stopCheckingEngine()
        unstartedTrack = nil
        stateLock.withLock {
            $0.playingTrack = nil
            $0.playingTrackDuration = nil
            $0.isPlaying = false
            $0.segmentStart = 0
            $0.anchorPosition = 0
            $0.anchorInstant = nil
        }
        audioFile = nil
        needsReschedule = false
    }

    public func stopPlaying(sha1Hash: String, atIndex index: Int) -> Bool {
        if index == -1 { return skip(sha1Hash: sha1Hash) }
        Log.d("should stop playing \(sha1Hash) at index \(index)")
        return stateLock.withLock { state in
            guard state.trackQueue.indices.contains(index),
                  state.trackQueue[index] == sha1Hash
            else { return false }
            state.trackQueue.remove(at: index)
            return true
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
        dispatchQueue.async { [weak self] in self?.skipPlayingTrack() }
    }

    // The comparison and the skip are one step on dispatchQueue, so the track
    // can't change between them. Must not be called on dispatchQueue.
    public func skip(sha1Hash: String) -> Bool {
        dispatchQueue.sync {
            if let track = playingTrack {
                guard track.SHA1 == sha1Hash else { return false }
                skipPlayingTrack()
                return true
            }
            // Nothing is playing (the engine would not start), so clients show the
            // head of the queue as the current track: drop it and try the next.
            let dropped = stateLock.withLock { state in
                guard state.trackQueue.first == sha1Hash else { return false }
                state.trackQueue.removeFirst()
                return true
            }
            if dropped { serviceQueue() }
            return dropped
        }
    }

    // must be called on dispatchQueue
    private func skipPlayingTrack() {
        if let track = playingTrack {
            do {
                try historyWriter.writeSkip(of: track.SHA1, at: Date())
            } catch {
                Log.d("coudn't write history: \(error)")
            }
            // keep skipped songs out of history (track these?)
            stateLock.withLock { $0.playingTrack = nil }
        }
        // invalidate any in-flight completion callback before stopping the node
        playGeneration &+= 1
        playerNode.stop()
        playingDone()
    }

    public func pause() {
        Log.d("calling pause")
        isPaused = true
        dispatchQueue.async { [weak self] in
            guard let self else { return }
            // read the position first: a paused node no longer reports one
            self.holdPosition()
            self.cancelRetry()
            self.stopCheckingEngine()
            self.playerNode.pause()
            // set again: a track start queued ahead of this block clears it
            self.isPaused = true
        }
    }

    public func resume() {
        isPaused = false
        dispatchQueue.async { [weak self] in
            guard let self else { return }
            // set again: a pause() block queued ahead of this one sets it
            self.isPaused = false
            self.failedPicks = 0
            // With no file loaded nothing is connected to the engine, and starting
            // it raises an Objective-C exception that Swift cannot catch. There
            // may be a queue left over from an engine that would not start.
            guard self.audioFile != nil else {
                self.serviceQueue()
                self.pickIfRunOut()
                return
            }
            // the pending retry will start it
            guard !self.retryPending else { return }
            // play() on a stopped engine raises, and what was scheduled on the
            // node can't be relied on: schedule it again
            if !self.needsReschedule && !self.engine.isRunning {
                self.holdPosition()
                self.playGeneration &+= 1
                self.playerNode.stop()
                self.needsReschedule = true
            }
            if self.needsReschedule {
                self.restartPlayingTrack()
                return
            }
            self.playerNode.play()
            self.stateLock.withLock {
                if $0.anchorInstant == nil { $0.anchorInstant = .now }
            }
            self.startCheckingEngine()
        }
    }

    // MARK: - handoff

    // Must not be called on dispatchQueue. Writes no history.
    public func takeQueue(ifHead: String?) throws -> QueueHandoff {
        try dispatchQueue.sync {
            if let current = playingTrack?.SHA1 {
                guard ifHead == nil || ifHead == current else { throw QueueHandoffError.queueChanged }
                // read the position before the node is stopped
                holdPosition()
            }
            // one locked step: other threads edit the pending queue
            let taken = stateLock.withLock { state -> QueueHandoff? in
                let current = state.playingTrack?.SHA1
                let tracks = (current.map { [$0] } ?? []) + state.trackQueue
                guard ifHead == nil || ifHead == tracks.first else { return nil }
                state.trackQueue = []
                return QueueHandoff(tracks: tracks,
                                    position: current == nil ? 0 : state.anchorPosition,
                                    isPaused: state.isPaused)
            }
            guard let taken else { throw QueueHandoffError.queueChanged }
            // invalidate any in-flight completion callback before stopping the node
            playGeneration &+= 1
            playerNode.stop()
            clearPlayingTrack()
            isPaused = false
            return taken
        }
    }

    // Must not be called on dispatchQueue. Writes no history.
    public func replaceQueue(with handoff: QueueHandoff, expecting: [String]) throws {
        try dispatchQueue.sync {
            _ = try pendingQueue(expecting: expecting)

            // everything that can fail comes before anything is changed
            var tracks = handoff.tracks
            var position = handoff.position.isFinite ? max(0, handoff.position) : 0
            var next: (hash: String, file: AVAudioFile, duration: TimeInterval)?
            while let hash = tracks.first {
                guard let (_, url) = trackFinder.track(forHash: hash),
                      let file = try? AVAudioFile(forReading: url)
                else { throw QueueHandoffError.unreadableTrack(hash) }
                tracks.removeFirst()
                let sampleRate = file.processingFormat.sampleRate
                let duration = Double(file.length) / sampleRate
                // compared as seconds first: a huge position won't fit in a frame count
                if position < duration, AVAudioFramePosition(position * sampleRate) < file.length {
                    next = (hash, file, duration)
                    break
                }
                position = 0
            }
            if let next, !handoff.isPaused { try startEngine(for: next.file) }

            let track = next.flatMap { trackFinder.audioTrack(forHash: $0.hash) }
            // play() and the queue edits don't come through dispatchQueue, so
            // swap the queue only if it is still the one that was checked
            let rest = tracks
            let start = position
            let duration = next?.duration
            let hasTrack = next != nil
            let paused = hasTrack && handoff.isPaused
            var swapped = false
            while !swapped {
                let pending = try pendingQueue(expecting: expecting)
                swapped = stateLock.withLock {
                    guard $0.trackQueue == pending else { return false }
                    $0.trackQueue = rest
                    $0.playingTrack = track
                    $0.playingTrackDuration = duration
                    $0.isPlaying = hasTrack
                    $0.isPaused = paused
                    $0.segmentStart = start
                    $0.anchorPosition = start
                    $0.anchorInstant = nil
                    return true
                }
            }

            cancelRetry()
            stopCheckingEngine()
            unstartedTrack = nil
            playGeneration &+= 1
            playerNode.stop()
            audioFile = next?.file
            // a paused handoff is left here for resume() to schedule
            needsReschedule = next != nil
            guard let next else { return }
            applyGain(forHash: next.hash)
            if !handoff.isPaused { restartPlayingTrack() }
        }
    }

    // must be called on dispatchQueue. The pending queue, if what the player
    // holds is `expecting` or a suffix of it, counting only tracks that have
    // metadata (clients never see the others).
    private func pendingQueue(expecting: [String]) throws -> [String] {
        let (current, pending) = stateLock.withLock { ($0.playingTrack?.SHA1, $0.trackQueue) }
        let known = { (hash: String) in self.trackFinder.audioTrack(forHash: hash) != nil }
        let present = ((current.map { [$0] } ?? []) + pending).filter(known)
        let expected = expecting.filter(known)
        guard expected.suffix(present.count).elementsEqual(present) else {
            throw QueueHandoffError.queueChanged
        }
        return pending
    }

    // must be called on dispatchQueue
    private func applyGain(forHash hash: String) {
        // resolve and apply this track's gain (track > album > artist).
        // globalGain is in dB and clamped by AVAudioUnitEQ to -96...24.
        let gainDB = volumeSource?.gainDecibels(forHash: hash) ?? 0
        eq.globalGain = Float(max(-96, min(24, gainDB)))
        if gainDB != 0 { Log.d("applying \(gainDB) dB gain to \(hash)") }
    }

    // must be called on dispatchQueue. Starts a stopped engine, wired for `file`
    // (an engine with nothing connected raises when started).
    private func startEngine(for file: AVAudioFile) throws {
        guard !engine.isRunning else { return }
        connectOutput()
        connectPlayer(format: file.processingFormat)
        engine.prepare()
        do {
            try startEngine(engine)
        } catch {
            Log.e("couldn't start the audio engine for a handoff: \(error)")
            throw QueueHandoffError.outputUnavailable
        }
    }

    // must be called on dispatchQueue
    private func connectPlayer(format: AVAudioFormat) {
        engine.connect(playerNode, to: eq, format: format)
        engine.connect(eq, to: engine.mainMixerNode, format: format)
    }

    // must be called on dispatchQueue (see play()/skip()/the completion callback)
    fileprivate func serviceQueue() {
        guard let nextTrackHash = stateLock.withLock({ state -> String? in
            guard !state.isPlaying, !state.trackQueue.isEmpty else { return nil }
            return state.trackQueue.removeFirst()
        }) else { return }
        guard let (_, url) = trackFinder.track(forHash: nextTrackHash) else {
            Log.e("no file for queued track \(nextTrackHash), dropping it")
            dropped(nextTrackHash)
            return
        }
        let track = trackFinder.audioTrack(forHash: nextTrackHash)
        stateLock.withLock {
            $0.playingTrack = track
            $0.isPlaying = true
        }
        let file: AVAudioFile
        do {
            Log.d("about to play \(url)")
            file = try AVAudioFile(forReading: url)
        } catch {
            Log.e("error \(error)")
            // don't wedge the queue on a bad file — drop it and try the next one
            clearPlayingTrack()
            dropped(nextTrackHash)
            return
        }

        applyGain(forHash: nextTrackHash)

        pickedTrack = nil
        failedPicks = 0
        self.audioFile = file
        let duration = Double(file.length) / file.processingFormat.sampleRate
        stateLock.withLock {
            $0.playingTrackDuration = duration
            $0.isPaused = false
        }
        needsReschedule = true
        unstartedTrack = nextTrackHash
        restartPlayingTrack()
    }

    // must be called on dispatchQueue. Wires the graph for the file's format,
    // makes sure the engine is running and plays the file from `startFrame`.
    // Throws only if the engine won't start.
    private func startPlayback(of file: AVAudioFile, fromFrame startFrame: AVAudioFramePosition) throws {
        // Reset the node first so its sample clock — which holdPosition() reads —
        // starts at 0 for this segment.
        playerNode.stop()
        let format = file.processingFormat
        connectPlayer(format: format)
        if !engine.isRunning {
            engine.prepare()
            try startEngine(engine)
        }

        // now that the mixer has a real output format, attach the VU tap
        installMeterTapIfNeeded()

        let generation = playGeneration
        // This runs on AVFAudio's completion queue. It must not hold a strong
        // reference to the player, even briefly: if that were the last one,
        // deinit would tear the engine down on that queue, which traps.
        let queue = dispatchQueue
        let completion: @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void = { [weak self] _ in
            queue.async { [weak self] in
                // .dataPlayedBack only fires on genuine end-of-track (pause
                // suspends rendering, it does not "play back" the data), so
                // the generation counter guards against a stale callback after
                // skip() / next-track. We must NOT gate on isPaused — a
                // completion racing with a just-issued pause would otherwise be
                // swallowed and stall the queue forever. A stopped engine means
                // the output changed: configurationChanged() takes it from here.
                guard let self, generation == self.playGeneration, self.engine.isRunning else { return }
                Log.d("scheduled file finished; advancing queue")
                self.playingDone()
            }
        }
        // offline rendering (the tests) has no device to play the data back on
        let callbackType: AVAudioPlayerNodeCompletionCallbackType =
            engine.isInManualRenderingMode ? .dataRendered : .dataPlayedBack
        if startFrame == 0 {
            playerNode.scheduleFile(file, at: nil, completionCallbackType: callbackType,
                                    completionHandler: completion)
        } else {
            playerNode.scheduleSegment(file, startingFrame: startFrame,
                                       frameCount: AVAudioFrameCount(file.length - startFrame),
                                       at: nil, completionCallbackType: callbackType,
                                       completionHandler: completion)
        }
        // published before play(), so the node's new clock is never added to the
        // last segment's start
        let start = Double(startFrame) / format.sampleRate
        stateLock.withLock {
            $0.segmentStart = start
            $0.anchorPosition = start
            $0.anchorInstant = .now
        }
        playerNode.play()
        Log.d("player playing \(playerNode.isPlaying)")
    }

    // must be called on dispatchQueue, with the position held. Plays the current
    // track from that position, trying again later if the engine won't start.
    // `retry` counts the delayed attempts made so far.
    private func restartPlayingTrack(retry: Int = 0) {
        cancelRetry()
        guard let file = audioFile else { return }
        let position = stateLock.withLock { $0.anchorPosition }
        let startFrame = max(0, AVAudioFramePosition(position * file.processingFormat.sampleRate))
        // the output went away just as the track ended
        guard startFrame < file.length else {
            playingDone()
            return
        }
        do {
            try startPlayback(of: file, fromFrame: startFrame)
            needsReschedule = false
            unstartedTrack = nil
            startCheckingEngine()
            if retry > 0 { Log.w("the audio engine started on retry \(retry)") }
        } catch {
            // The output is at fault, not the track, so it stays current, at its
            // position, while the engine is tried again.
            guard retry < retryDelays.count else {
                giveUpStarting(error)
                return
            }
            let delay = retryDelays[retry]
            Log.w("couldn't start the audio engine, retry \(retry + 1) of \(retryDelays.count) in \(delay)s: \(error)")
            retryPending = true
            let generation = retryGeneration
            scheduleRetry(dispatchQueue, delay) { [weak self] in
                // isPaused: a pause() whose block is still queued
                guard let self, generation == self.retryGeneration, !self.isPaused else { return }
                self.connectOutput()
                self.restartPlayingTrack(retry: retry + 1)
            }
        }
    }

    // must be called on dispatchQueue
    private func cancelRetry() {
        retryGeneration &+= 1
        retryPending = false
    }

    // must be called on dispatchQueue. Waits for play(), resume() or a new output.
    private func giveUpStarting(_ error: Error) {
        stopCheckingEngine()
        guard let hash = unstartedTrack else {
            Log.e("giving up on restarting the audio engine, pausing: \(error)")
            isPaused = true
            return
        }
        // the next track would fail too: keep the queue
        Log.e("giving up on starting the audio engine, keeping the queue: \(error)")
        clearPlayingTrack()
        stateLock.withLock { $0.trackQueue.insert(hash, at: 0) }
    }

    // must be called on dispatchQueue
    private func startCheckingEngine() {
        guard healthCheck == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: dispatchQueue)
        timer.schedule(deadline: .now() + healthCheckInterval, repeating: healthCheckInterval)
        timer.setEventHandler { [weak self] in self?.checkEngine() }
        healthCheck = timer
        timer.resume()
    }

    // must be called on dispatchQueue
    private func stopCheckingEngine() {
        healthCheck?.cancel()
        healthCheck = nil
    }

    // must be called on dispatchQueue. An engine can stop without posting a
    // configuration change, and then nothing else would move the queue on.
    func checkEngine() {
        guard audioFile != nil, !isPaused, !retryPending, !engine.isRunning else { return }
        Log.w("the audio engine stopped without notice, restarting it")
        configurationChanged()
    }

    // must be called on dispatchQueue
    private func connectOutput() {
        let outputFormat = engine.outputNode.outputFormat(forBus: 0)
        // connecting with an empty format (no output device) raises
        if outputFormat.channelCount > 0, outputFormat.sampleRate > 0 {
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: outputFormat)
        }
    }

    // must be called on dispatchQueue
    private func configurationChanged() {
        Log.w("restarting after an audio output change")
        // this replaces any retry of the old output
        cancelRetry()

        // the tap and the connection to the output have the old output's format
        if didInstallMeterTap {
            engine.mainMixerNode.removeTap(onBus: 0)
            didInstallMeterTap = false
        }
        // no tap, no new levels: don't keep reporting the last ones if the player
        // is paused or the restart fails
        meterLevels.withLock { $0 = (left: 0, right: 0) }
        connectOutput()

        guard audioFile != nil else {
            serviceQueue()
            return
        }
        holdPosition()
        // invalidate the completion callback before stopping the node
        playGeneration &+= 1
        playerNode.stop()
        needsReschedule = true
        if !isPaused { restartPlayingTrack() }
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
        // not self: the tap runs on AVFAudio's thread
        let levels = meterLevels
        mixer.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            Self.measure(buffer, into: levels)
        }
    }

    // Compute per-channel RMS for one buffer and fold it into the moving average.
    // When the node is paused/idle the engine keeps delivering silent buffers, so
    // the average decays to zero on its own — the meter goes dark without any
    // explicit reset (configurationChanged(), which removes the tap, has to zero
    // it). Runs on the realtime audio thread: no allocations, no locks
    // beyond the single guarded write.
    private static func measure(_ buffer: AVAudioPCMBuffer,
                                into meterLevels: OSAllocatedUnfairLock<(left: Float, right: Float)>) {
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
