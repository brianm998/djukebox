import Foundation
import AVFoundation
import Dispatch
import os
import DJukeboxCommon

// this class uses AVQueuePlayer to play remote audio urls locally, keeping it in a doghouse.

// The 'doghouse' is that we only keep a single item in the AVQueuePlayer's queue at a time.
// this approach seems to avoid problems seen with other approaches, specifically running in the
// background properly, and playing each track fully without skipping back.
// The one exception is the handoff at the end of a track: the next item goes in behind the
// finished one before that is removed, so the player is never empty while a playable track
// is queued (iOS may take an empty player to mean playback is over). Nothing is preloaded
// while a track plays.
// @unchecked Sendable: an AudioPlayerType (a non-isolated DJukeboxCommon protocol).
// Playback runs through a single AVQueuePlayer and the queue/trackMap mutations are
// driven from the main thread: AVFoundation's end-of-item and failure signals hop
// there first. See the client concurrency note in AsyncAudioPlayer.
public class AVDoghouseAudioPlayer: NSObject, AudioPlayerType, @unchecked Sendable {

    public var trackQueue: [String] = []

    // Play Forever: the hash of a song to play now that the queue has nothing to
    // load, or nil (always, while it is off). It is given the tracks that failed
    // as bad, which must not be picked again, and told when only a download will
    // do. A pick is loaded straight into the player, never into trackQueue.
    // Called on the main thread.
    var pickSong: (@MainActor (_ bad: Set<String>, _ downloadsOnly: Bool) -> String?)?
    var isPlayForeverOn: (@MainActor () -> Bool)?
    private var badTracks: Set<String> = []

    // Play Forever: set while playback goes on without a server that couldn't be
    // streamed from. Queued streams are passed over (and stay queued) and only
    // downloads are picked. Main thread only, like the two below.
    private(set) var isServerUnreachable = false
    private var serverPollTask: Task<Void, Never>?
    // times the server answered since a stream last played to its end
    private var streamRetries = 0

    // Set once the server can't be streamed from because the app has gone
    // offline: only downloads play. Main thread only.
    private var isServerGone = false

    var hasNothingLoaded: Bool { player.items().isEmpty }

    public var playingTrack: AudioTrackType? {
        var items = player.items()
        if items.count > 0 {
            let first = items.removeFirst()
            if let hash = trackMap[first] {
                if let (track, _) = self.trackFinder.track(forHash: hash) {
                    return track
                }
                // the URL may not resolve right now, but the head is still known
                return trackFinder.audioTrack(forHash: hash)
            }
        }
        return nil
    }

    // The one seek still waiting for the head item to be ready and playback to
    // be wanted. Main thread only, like the rest of the seek state.
    var seekTime: CMTime?
    // what has been handed to AVFoundation and not answered, so that the
    // several signals that can apply seekTime issue it only once
    private var seekingTime: CMTime?
    private weak var seekingItem: AVPlayerItem?
    private(set) var seeksIssued = 0   // for tests
    // The item of a handed-over queue that must not be heard before its seek
    // is done, and whether the exact seek was refused.
    private weak var exactStartItem: AVPlayerItem?
    private var exactSeekFailed = false

    // True while playback waits for that seek: nothing may call play().
    private var awaitsExactStart: Bool {
        guard seekTime != nil, let exactStartItem else { return false }
        return player.items().first === exactStartItem
    }

    // The next handoff's first track, loaded ahead of time. Main thread only.
    private struct PreparedHandoff {
        let hash: String
        let url: URL
        let asset: AVURLAsset
    }
    private var preparedHandoff: PreparedHandoff?
    var preparedHandoffHash: String? { preparedHandoff?.hash }   // for tests
    private var playingObservation: NSKeyValueObservation?

    // The playback point, in seconds, within the current item; nil when there is
    // none to report (no item, or one that hasn't loaded yet). A seek still
    // pending is where the item will play from, so it is reported instead.
    public var playingTrackPosition: TimeInterval? {
        get {
            if isHeld { return heldPosition }
            if let seekTime, !player.items().isEmpty { return CMTimeGetSeconds(seekTime) }
            let currentTime = player.currentTime()
            guard currentTime.isValid, currentTime.isNumeric else { return nil }
            let seconds = CMTimeGetSeconds(currentTime)
            return seconds.isFinite ? seconds : nil
        }
        set(newValue) {
            if let newValue, newValue.isFinite {
                let seekTime = CMTime(seconds: newValue, preferredTimescale: 600)
                self.logPlayerStatus()
                Log.i("trying to seek to \(seekTime)")
                if isHeld { heldPosition = newValue }
                self.seekTime = seekTime
                applyPendingSeek()
            }
        }
    }

    public var playingTrackDuration: TimeInterval? {
        // The playback point, in seconds, within the timeline of the sound associated with the audio player.
        if let playingTrack { return playingTrack.timeInterval }
        return nil
    }

    public var isPaused = false {
        didSet(oldValue) {
            Log.i(isPaused)
            // whoever sets this decides whether to play; a pending retry mustn't
            resumeWhenReachable = false
            cancelStallWatch()
            if isPaused {
                player.pause()
                closeAdvanceHold()   // nothing is about to play
            } else {
                startPlayer()
            }
        }
    }

    // Set while the queue is stopped on a track that couldn't be played. The
    // track is at the head of trackQueue and nothing is loaded. Main thread only.
    private var heldProblem: PlaybackProblem?
    private var heldPosition: TimeInterval?
    private var resumeWhenReachable = false
    private var retryTask: Task<Void, Never>?
    // bad tracks since one last loaded; and automatic retries since then
    private var failuresInARow = 0
    private var automaticRetries = 0
    static let maxFailuresInARow = 3
    static let maxAutomaticRetries = 5

    // An interruption, a pause or a lost output route: a held track must not
    // start playing by itself any more. True if it was going to. Main thread only.
    func suspendAutomaticResume() -> Bool {
        guard isHeld, resumeWhenReachable else { return false }
        resumeWhenReachable = false
        return true
    }

    // Undoes the above. False if nothing is held, so the caller should resume
    // the usual way. Main thread only.
    func restoreAutomaticResume() -> Bool {
        guard isHeld else { return false }
        resumeWhenReachable = true
        return true
    }

    private var isHeld: Bool { heldProblem != nil && !trackQueue.isEmpty }

    // What the UI should tell the user; nil while there is nothing wrong.
    public var playbackProblem: PlaybackProblem? { isHeld ? heldProblem : nil }

    // Asked before retrying a held stream; nil means no automatic retry.
    let serverIsReachable: (@Sendable () async -> Bool)?
    private let retryDelay: Duration

    let trackFinder: TrackCatalog

    let historyWriter: HistoryWriterType

    private let playbackLog: PlaybackLog
    private weak var startedItem: AVPlayerItem?   // the last one logged as started
    private var rateLogObserver: NSObjectProtocol?

    // Open from the end of one track until the next one is playing, or there
    // is nothing left to wait for.
    private let advanceHold: AdvanceHold

    // One PlaybackGain per AVPlayerItem (each drives its own MTAudioProcessingTap),
    // so a track's boost can never bleed into the next during the queue handoff.
    // Guarded by a lock because it is touched from the main thread (play / live
    // preview) and the end-of-item notification thread. Local streaming playback
    // is boosted above unity here (AVPlayer.volume can't).
    private let itemGains = OSAllocatedUnfairLock(initialState: [AVPlayerItem: PlaybackGain]())

    private func setGain(_ gain: PlaybackGain, for item: AVPlayerItem) {
        itemGains.withLock { $0[item] = gain }
    }
    private func gain(for item: AVPlayerItem) -> PlaybackGain? {
        itemGains.withLock { $0[item] }
    }
    private func forgetGain(for item: AVPlayerItem) {
        itemGains.withLock { $0[item] = nil }
    }
    private func forgetAllGains() {
        itemGains.withLock { $0.removeAll() }
    }

    // drop everything remembered about an item that is leaving the player
    private func forget(_ item: AVPlayerItem) {
        forgetGain(for: item)
        trackMap[item] = nil
        statusObservations[item] = nil
    }

    // Looks up a track's saved gain (dB) from the server; injected so this player
    // stays decoupled from the networking layer. play() (part of the synchronous,
    // non-isolated AudioPlayerType shared with the server) can't itself await this,
    // so applySavedGain() below fires it in its own Task; nil => everything at unity.
    let savedGainForHash: (@Sendable (String) async -> Double)?

    // Consumes AVPlayerItemDidPlayToEndTime via `for await` instead of an @objc
    // selector; cancelled in deinit (Task is Sendable, unlike a Notification
    // observer token, so this needs no nonisolated(unsafe) escape hatch).
    private var endOfItemTask: Task<Void, Never>?

    // Same for AVPlayerItemFailedToPlayToEndTime. An item that can't even load
    // never posts it, so each item's status is observed too (statusObservations).
    private var failedItemTask: Task<Void, Never>?
    private var statusObservations: [AVPlayerItem: NSKeyValueObservation] = [:]

    // Shared VU-meter sink handed to every item's gain tap, so the tap that's
    // currently rendering publishes per-channel output levels. Injected by Client
    // so the same meter feeds the AudioLevelMonitor driving the tubes.
    public let levelMeter: AudioLevelMeter

    // replaced by rebuildPlayer()
    private(set) var player: AVQueuePlayer

    // Recovery from a pause the app didn't ask for. Main thread only.
    private var stallTask: Task<Void, Never>?
    private var rateChangeTask: Task<Void, Never>?
    private let stallGrace: Duration
    static let maxStallRetries = 3
    private(set) var stallRetries = 0   // for tests
    // while either is set, playback must not restart by itself
    private var isInterrupted = false
    private var isOutputRouteLost = false

    fileprivate func logPlayerStatus() {
        switch player.timeControlStatus {
        case .paused:
            Log.i("paused")
        case .waitingToPlayAtSpecifiedRate:
            Log.i("waitingToPlayAtSpecifiedRate")
        case .playing:
            Log.i("playing")
        default:
            Log.i("unknown default")
        }
    }
    
    public init(trackFinder: TrackCatalog,
                historyWriter: HistoryWriterType,
                savedGainForHash: (@Sendable (String) async -> Double)? = nil,
                levelMeter: AudioLevelMeter = AudioLevelMeter(),
                serverIsReachable: (@Sendable () async -> Bool)? = nil,
                retryDelay: Duration = .seconds(1),
                backgroundTasks: BackgroundTaskProviding = SystemBackgroundTasks(),
                stallGrace: Duration = .seconds(1),
                player: AVQueuePlayer = AVQueuePlayer(),
                playbackLog: PlaybackLog = .shared)
    {
        self.playbackLog = playbackLog
        self.player = player
        self.stallGrace = stallGrace
        self.advanceHold = AdvanceHold(tasks: backgroundTasks)
        self.serverIsReachable = serverIsReachable
        self.retryDelay = retryDelay
        self.trackFinder = trackFinder
        self.historyWriter = historyWriter
        self.savedGainForHash = savedGainForHash
        self.levelMeter = levelMeter

        super.init()

        configurePlayer()
        // says why the rate changed, and doesn't depend on the status changing
        let rateChanges = NotificationCenter.default.notifications(named: AVPlayer.rateDidChangeNotification)
        self.rateChangeTask = Task { [weak self] in
            for await note in rateChanges {
                guard let self else { return }
                await self.playerRateDidChange(note: note)
            }
        }
        let notifications = NotificationCenter.default.notifications(named: .AVPlayerItemDidPlayToEndTime)
        self.endOfItemTask = Task { [weak self] in
            for await note in notifications {
                guard let self else { return }
                await self.playerDidFinishPlaying(note: note)
            }
        }
        let failures = NotificationCenter.default.notifications(named: .AVPlayerItemFailedToPlayToEndTime)
        self.failedItemTask = Task { [weak self] in
            for await note in failures {
                guard let self else { return }
                await self.playerDidFailToPlay(note: note)
            }
        }

        /*
        // XXX testing
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in

            let currentTime = self.player.currentTime()

            // convert to seconds
            let seconds = Double(currentTime.value)/Double(currentTime.timescale)
            switch self.player.timeControlStatus {
            case .paused:
                Log.d("player rate \(self.player.rate) seconds \(seconds) paused")
            case .waitingToPlayAtSpecifiedRate:
                Log.d("player rate \(self.player.rate) seconds \(seconds) waitingToPlayAtSpecifiedRate")
            case .playing:
                Log.d("player rate \(self.player.rate) seconds \(seconds) playing")
            }
        }
*/
    }

    // Everything that is tied to the one AVQueuePlayer, apart from its items.
    private func configurePlayer() {
        let playbackLog = self.playbackLog
        player.automaticallyWaitsToMinimizeStalling = true
        // left to itself the player drops a finished item, emptying itself before
        // advance(after:) can put the next one behind it
        player.actionAtItemEnd = AVPlayer.ActionAtItemEnd.none
        playingObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            let waiting = player.reasonForWaitingToPlay?.rawValue
            playbackLog.record("status \(Self.name(of: status))"
                               + (waiting.map { " reason=\($0)" } ?? ""))
            Task { @MainActor in
                if status == .playing {
                    self?.closeAdvanceHoldIfPlaying()
                    self?.applyPendingSeek()
                } else if status == .paused {
                    self?.watchForStall()
                } else {
                    // run dry: a stream may have lost its server
                    self?.replaceStoppedStream()
                }
            }
        }
        // logged on the posting thread: after a hop the rate may have changed again
        rateLogObserver = NotificationCenter.default.addObserver(
            forName: AVPlayer.rateDidChangeNotification, object: player, queue: nil
        ) { note in
            let rate = (note.object as? AVPlayer)?.rate ?? 0
            // spelled out: the SDK ties AVPlayer.rateDidChangeReasonKey to the main actor
            let reason = note.userInfo?["AVPlayerRateDidChangeReasonKey"] as? String
            playbackLog.record("rate \(rate) reason=\(reason ?? "none")")
        }
    }

    // After the system restarts its media server the player and its items are
    // dead. Start again with a new player and the current track at its position.
    // trackQueue stays as it is. No history is written: nothing was played or
    // skipped. A held queue has nothing loaded, so its retry carries on.
    @MainActor
    func rebuildPlayer() {
        let current = player.items().first.flatMap { trackMap[$0] }
        let position = playingTrackPosition
        let exact = awaitsExactStart
        let play = !isPaused && !isInterrupted && !isOutputRouteLost
        playbackLog.record("rebuilding the player")
        cancelStallWatch()   // it was watching the old player

        playingObservation?.invalidate()
        if let rateLogObserver { NotificationCenter.default.removeObserver(rateLogObserver) }
        player.pause()
        player.removeAllItems()
        trackMap = [:]
        statusObservations = [:]
        forgetAllGains()
        levelMeter.reset()
        seekingTime = nil
        seekingItem = nil
        startedItem = nil

        player = AVQueuePlayer()
        configurePlayer()

        if let current {
            if !play && !isPaused { isPaused = true }
            seekTime = position.flatMap {
                $0 > 0 ? CMTime(seconds: $0, preferredTimescale: 600) : nil
            }
            // starts it unless paused; a stream may have no URL right now
            if !enqueue(sha1Hash: current, alwaysAdd: true) {
                seekTime = nil
                holdOrPlayWithoutServer(current, at: position ?? 0)
            } else if exact {
                startExactly()
            }
        }
        if player.items().isEmpty { closeAdvanceHold() }
    }

    private static func name(of status: AVPlayer.TimeControlStatus) -> String {
        switch status {
        case .paused: return "paused"
        case .waitingToPlayAtSpecifiedRate: return "waiting"
        case .playing: return "playing"
        @unknown default: return "unknown"
        }
    }

    deinit {
        if let rateLogObserver { NotificationCenter.default.removeObserver(rateLogObserver) }
        endOfItemTask?.cancel()
        failedItemTask?.cancel()
        retryTask?.cancel()
        serverPollTask?.cancel()
        rateChangeTask?.cancel()
        stallTask?.cancel()
    }

    private func playerRateDidChange(note: Notification) async {
        guard note.object as AnyObject? === player else { return }
        let noteBox = UncheckedSendableBox(note)
        await MainActor.run {
            let reason = noteBox.value.userInfo?[AVPlayer.rateDidChangeReasonKey]
                as? AVPlayer.RateDidChangeReason
            if self.isStalled {
                Log.w("player stopped without being asked to: \(reason?.rawValue ?? "unknown")")
            }
            self.watchForStall()
        }
    }

    // Wanting to play, with an item, yet paused: something outside the app did
    // that. Buffering is .waitingToPlayAtSpecifiedRate, not this. An item at its
    // end is isStoppedAtEnd, and a failed one is left to itemDidFail().
    @MainActor
    private var isStalled: Bool {
        guard let item = stoppedItem else { return false }
        return !isAtEnd(item)
    }

    // The same, with 0.25 s or less left. Usually a track ending by itself, with
    // advance(after:) on its way; but no end notification comes if something
    // outside paused it just before the end.
    @MainActor
    private var isStoppedAtEnd: Bool {
        guard let item = stoppedItem else { return false }
        return isAtEnd(item)
    }

    @MainActor
    private var stoppedItem: AVPlayerItem? {
        guard !isPaused, !awaitsExactStart, player.timeControlStatus == .paused,
              let item = player.currentItem, item.status != .failed
        else { return nil }
        return item
    }

    @MainActor
    private func isAtEnd(_ item: AVPlayerItem) -> Bool {
        let duration = item.duration
        guard duration.isNumeric else { return false }
        return CMTimeGetSeconds(duration) - CMTimeGetSeconds(item.currentTime()) <= 0.25
    }

    // Give a stall a grace period to clear up, then call play() a few times.
    // isPaused stays false meanwhile, so an interruption arriving late still sees
    // a playing queue to resume. If nothing takes, say that we are paused. A
    // track still stopped at its end is finished instead: play() may have
    // nothing left to play.
    @MainActor
    private func watchForStall() {
        guard stallTask == nil, stoppedItem != nil else { return }
        // the app may be suspended once it falls silent
        advanceHold.openIfClosed()
        let grace = stallGrace
        stallTask = Task { @MainActor [weak self] in
            for attempt in 0...Self.maxStallRetries {
                try? await Task.sleep(for: grace)
                guard !Task.isCancelled, let self else { return }
                let atEnd = self.isStoppedAtEnd
                guard atEnd || self.isStalled else { break }
                let mayPlay = !self.isInterrupted && !self.isOutputRouteLost
                if atEnd && mayPlay {
                    self.playbackLog.record("stopped at the end of the track: advancing")
                    self.stallTask = nil
                    // a late end notification finds the item gone and does nothing
                    self.advance(after: self.player.currentItem)
                    return
                }
                if attempt == Self.maxStallRetries || !mayPlay {
                    Log.w("playback stays stopped; showing it as paused")
                    self.playbackLog.record("playback stays stopped; shown as paused")
                    self.isPaused = true   // also ends this watch
                    return
                }
                Log.w("restarting playback that stopped by itself")
                self.stallRetries += 1
                self.playbackLog.record("automatic retry \(attempt + 1): restarting stopped playback")
                self.player.play()
                self.applyPendingSeek()
            }
            self?.stallTask = nil
            self?.closeAdvanceHoldIfPlaying()
        }
    }

    private func cancelStallWatch() {
        stallTask?.cancel()
        stallTask = nil
    }

    // Audio-session interruptions and a lost output route, reported by
    // PlaybackInterruptions. Main thread only.
    func interruptionBegan() {
        isInterrupted = true
        cancelStallWatch()
    }

    func interruptionEnded() {
        isInterrupted = false
    }

    func outputRouteLost() {
        isOutputRouteLost = true
        cancelStallWatch()
    }

    // The user asked to play, which overrides both.
    private func allowPlayback() {
        isInterrupted = false
        isOutputRouteLost = false
    }

    public func clearQueue() {
        player.removeAllItems()
        trackQueue = []
        trackMap = [:]
        seekTime = nil   // it was meant for a track that is gone now
        statusObservations = [:]
        forgetAllGains()
        levelMeter.reset()
        releaseHold()
        forgetUnreachableServer()
        failuresInARow = 0
        automaticRetries = 0
        closeAdvanceHold()
    }

    // Both indexes must be inside the queue. The caller's list can be stale (the
    // queue advances underneath it), so a fromIndex that now holds another track
    // is resolved by hash; false if the track is no longer queued.
    public func move(track: AudioTrackType, fromIndex: Int, toIndex: Int) -> Bool {
        guard trackQueue.indices.contains(fromIndex),
              trackQueue.indices.contains(toIndex),
              let index = queueIndex(of: track.SHA1, expectedAt: fromIndex)
        else { return false }
        trackQueue.remove(at: index)
        trackQueue.insert(track.SHA1, at: toIndex)
        return true
    }
    
    // An index of -1 means the playing track. Any other index is a queue position,
    // resolved by hash if it is stale.
    public func stopPlaying(sha1Hash: String, atIndex index: Int) -> Bool {
        Log.d("should stop playing \(sha1Hash) trackQueue.count \(trackQueue.count)");

        if index == -1 {
            return skip(sha1Hash: sha1Hash)
        } else if index >= 0,
                  let queueIndex = queueIndex(of: sha1Hash, expectedAt: index)
        {
            Log.d("index \(queueIndex) needs to be removed")
            trackQueue.remove(at: queueIndex)
            return true
        }
        return false
    }

    public func skip(sha1Hash: String) -> Bool {
        if player.items().isEmpty {
            playbackLog.record("skip \(PlaybackLog.trackID(sha1Hash)) (not loaded)")
            // Nothing is loaded, so the UI's "playing" track is really the
            // first queued track that can be shown (stranded after a failed
            // advance, or unplayable offline). Drop it and load the next one,
            // so Stop always moves on.
            let shown = trackQueue.firstIndex { trackFinder.audioTrack(forHash: $0) != nil }
            var dropped = false
            if let index = trackQueue.first == sha1Hash ? 0 : shown,
               trackQueue[index] == sha1Hash
            {
                trackQueue.remove(at: index)
                dropped = true
            }
            seekTime = nil
            serviceQueueOrPick()   // starts the new item unless paused
            if player.items().isEmpty { closeAdvanceHold() }
            return dropped
        }
        guard playingTrack?.SHA1 == sha1Hash else { return false }
        self.skip()
        return true
    }

    // where this hash is in trackQueue: the expected index if it still matches,
    // otherwise its first occurrence
    private func queueIndex(of sha1Hash: String, expectedAt index: Int) -> Int? {
        if trackQueue.indices.contains(index),
           trackQueue[index] == sha1Hash
        {
            return index
        }
        return trackQueue.firstIndex(of: sha1Hash)
    }

    // Keyed by the player item (object identity) rather than its AVAsset: AVAsset
    // is non-Sendable and AVPlayerItem.init(asset:) is main-actor isolated, so
    // handing the asset off to the item and keying the map on the item avoids a
    // non-Sendable value living in two isolation regions at once.
    private var trackMap: [AVPlayerItem: String] = [:] // sha1 values

    public func play(sha1Hash: String) {
        self.play(sha1Hash: sha1Hash, alwaysAdd: false)
    }

    public func play(sha1Hash: String, alwaysAdd: Bool = false) {
        _ = enqueue(sha1Hash: sha1Hash, alwaysAdd: alwaysAdd)
    }

    // Put back a saved hash. One with no URL right now (a stream while offline)
    // is queued all the same, to be skipped until it can play.
    public func restore(sha1Hash: String) {
        if trackFinder.track(forHash: sha1Hash) != nil {
            play(sha1Hash: sha1Hash)
        } else {
            trackQueue.append(sha1Hash)
        }
    }

    // play(), reporting whether it inserted an item into the player (false when
    // it only queued the hash, or the hash doesn't resolve to a URL).
    private func enqueue(sha1Hash: String, alwaysAdd: Bool,
                         preparedAsset: AVURLAsset? = nil) -> Bool {
        guard let (_, url) = self.trackFinder.track(forHash: sha1Hash) else {
            return false
        }
        // Decide by what the player holds, not by whether the head resolves to a
        // track: a transient lookup failure must not let a second item in.
        // A held track is still the head, so it goes first.
        if !alwaysAdd, !player.items().isEmpty || isHeld {
            trackQueue.append(sha1Hash)
            return false
        }
        releaseHold()   // something is loaded now, so nothing is waiting
        let asset = preparedAsset ?? trackFinder.asset(for: url)
        let item = AVPlayerItem(asset: asset)
        trackMap[item] = sha1Hash
        observeStatus(of: item)   // before insert, which starts the load
        player.insert(item, after: nil)
        let gain = PlaybackGain(levelMeter: levelMeter)
        gain.setDecibels(masterGainDB)   // master only, until the saved value arrives
        setGain(gain, for: item)
        attachGain(to: item, asset: asset, gain: gain)
        applySavedGain(gain, forHash: sha1Hash)
        if !isPaused { startPlayer() }
        return true
    }

    private func observeStatus(of item: AVPlayerItem) {
        statusObservations[item] = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let status = item.status
            guard status != .unknown else { return }
            // KVO fires on AVFoundation's thread; hop like the notifications do
            let itemBox = UncheckedSendableBox(item)
            Task { @MainActor in
                if status == .failed {
                    self?.itemDidFail(itemBox.value)
                } else {
                    self?.itemDidLoad(itemBox.value)
                }
            }
        }
    }

    // Attach a gain tap to this item's audio. Tracks load asynchronously (the URL
    // is a remote stream), so the mix is set once the audio track is available.
    private func attachGain(to item: AVPlayerItem, asset: AVURLAsset, gain: PlaybackGain) {
        // AVPlayerItem / AVAudioMix are non-Sendable but we only ever touch them
        // on the main thread; box them to cross the load callback safely.
        let itemBox = UncheckedSendableBox(item)
        asset.loadTracks(withMediaType: .audio) { tracks, _ in
            guard let track = tracks?.first else { return }
            let mixBox = UncheckedSendableBox(gain.makeAudioMix(for: track))
            DispatchQueue.main.async {
                itemBox.value.audioMix = mixBox.value
            }
        }
    }

    // The master level last reported, so a new item starts attenuated.
    private var masterGainDB: Double = 0

    // for tests
    var currentLinearGain: Float? { player.currentItem.flatMap { gain(for: $0) }?.linearGain }

    public func setMasterGain(decibels: Double, reapply: Bool) {
        masterGainDB = decibels
        guard reapply else { return }
        for item in player.items() {
            if let gain = gain(for: item), let hash = trackMap[item] {
                applySavedGain(gain, forHash: hash)
            }
        }
    }

    // A fresh PlaybackGain starts at the master level, so just
    // apply this track's saved gain to ITS OWN gain object when the server
    // responds (a few ms on the LAN). Setting it is thread-safe (locked).
    private func applySavedGain(_ gain: PlaybackGain, forHash sha1Hash: String) {
        guard let savedGainForHash else { return }
        Task {
            let db = await savedGainForHash(sha1Hash)
            gain.setDecibels(db)
        }
    }

    // skips the currently playing song, removing it from the playlist
    public func skip() {
        if let hash = player.items().first.flatMap({ trackMap[$0] }) {
            playbackLog.record("skip \(PlaybackLog.trackID(hash))")
        }
        if let track = self.playingTrack {
            do {
                try historyWriter.writeSkip(of: track.SHA1, at: Date())
            } catch {
                Log.d("coudn't write history: \(error)")
            }
        }
        let skipped = player.items().first
        seekTime = nil   // it was meant for the skipped track
        let picked = serviceQueueOrPick()
        // with nothing to skip, this would drop the pick itself
        if skipped != nil || !picked { player.advanceToNextItem() }
        if let skipped { forget(skipped) }
        if player.items().isEmpty { closeAdvanceHold() }
    }

    // Seek the head item to seekTime, if it can be done now. Otherwise it stays
    // pending: the item becoming ready, playback starting and resume all come
    // back here.
    private func applyPendingSeek() {
        guard !isPaused, let time = seekTime,
              let item = player.items().first, item.status == .readyToPlay,
              !(seekingItem === item && seekingTime == time)
        else { return }
        Log.i("seeking to \(time)")
        seekingItem = item
        seekingTime = time
        seeksIssued += 1
        let seeking = ObjectIdentifier(player)
        let sought = ObjectIdentifier(item)
        let completion: @Sendable (Bool) -> Void = { [weak self] success in
            // called on whatever queue AVFoundation likes
            DispatchQueue.main.async {
                // a replaced player's answer says nothing about the new one
                guard let self, ObjectIdentifier(self.player) == seeking else { return }
                self.seekDidEnd(at: time, of: sought, success: success)
            }
        }
        if awaitsExactStart && !exactSeekFailed {
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero,
                        completionHandler: completion)
        } else {
            player.seek(to: time, completionHandler: completion)
        }
    }

    // A seek that didn't finish stays pending, and a newer one is left alone.
    private func seekDidEnd(at time: CMTime, of item: ObjectIdentifier, success: Bool) {
        let isLatest = seekingTime == time && seekingItem.map(ObjectIdentifier.init) == item
        if isLatest { seekingTime = nil }
        guard awaitsExactStart else {
            if success, seekTime == time { seekTime = nil }
            return
        }
        guard isLatest, seekTime == time else { return }
        if !success && !exactSeekFailed {
            Log.w("exact seek failed; seeking to the nearest position")
            exactSeekFailed = true
            applyPendingSeek()
            return
        }
        // there, or as near as it gets: better than staying silent
        seekTime = nil
        exactStartItem = nil
        if !isPaused { startPlayer() }
    }

    // MARK: - handoff. Moving a queue here or away is neither a play nor a skip.

    // Build and load the asset of the track a handoff will start with, so that
    // it starts sooner. Nothing is inserted: the queue and playback are as before.
    @MainActor
    func prepareHandoff(sha1Hash: String) async {
        cancelHandoff()
        guard let (_, url) = trackFinder.track(forHash: sha1Hash) else { return }
        let asset = handoffAsset(for: url)
        preparedHandoff = PreparedHandoff(hash: sha1Hash, url: url, asset: asset)
        do {
            _ = try await asset.load(.tracks, .duration)
        } catch {
            Log.w("couldn't prepare \(sha1Hash): \(error)")
            if preparedHandoff?.asset === asset { preparedHandoff = nil }
        }
    }

    @MainActor
    func cancelHandoff() {
        preparedHandoff?.asset.cancelLoading()
        preparedHandoff = nil
    }

    // Replace the queue with `handoff`, starting its first track exactly at its
    // position: nothing from before that is heard.
    @MainActor
    func startHandoff(_ handoff: QueueHandoff) {
        let prepared = preparedHandoff
        preparedHandoff = nil
        cancelStallWatch()
        // a playing player would start the new item as soon as it is inserted
        player.pause()
        clearQueue()
        allowPlayback()
        isPaused = handoff.isPaused
        guard let head = handoff.tracks.first else { return }
        trackQueue = Array(handoff.tracks.dropFirst())
        let position = handoff.position.isFinite ? max(0, handoff.position) : 0
        guard let (_, url) = trackFinder.track(forHash: head) else {
            holdOrPlayWithoutServer(head, at: position)
            return
        }
        seekTime = position > 0
            ? CMTime(seconds: position, preferredTimescale: 1_000_000) : nil
        let ready = prepared.flatMap { $0.hash == head && $0.url == url ? $0.asset : nil }
        _ = enqueue(sha1Hash: head, alwaysAdd: true,
                    preparedAsset: ready ?? handoffAsset(for: url))
        startExactly()   // before startPlayer's block runs
    }

    // What this player holds, or nil if nothing. It keeps playing: clearQueue()
    // once the other side has it.
    @MainActor
    func takeHandoff() -> QueueHandoff? {
        let current = player.items().first.flatMap { trackMap[$0] }
        let tracks = (current.map { [$0] } ?? []) + trackQueue
        guard !tracks.isEmpty else { return nil }
        let position = current != nil || isHeld ? playingTrackPosition ?? 0 : 0
        return QueueHandoff(tracks: tracks, position: max(0, position), isPaused: isPaused)
    }

    // hold playback of the head item until its pending seek is done exactly
    private func startExactly() {
        exactStartItem = player.items().first
        exactSeekFailed = false
    }

    private func handoffAsset(for url: URL) -> AVURLAsset {
        // a file can be indexed for exact times; a stream would be fetched whole
        url.isFileURL
            ? AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            : trackFinder.asset(for: url)
    }

    fileprivate func startPlayer() {
        Log.i()
        DispatchQueue.main.async {
            // paused again before we got here
            guard !self.isPaused else { return }
            self.logPlayerStatus()
            // if it does, the seek's completion comes back here
            if !self.awaitsExactStart { self.player.play() }
            self.applyPendingSeek()
            MainActor.assumeIsolated {
                // one waiting for its seek was never asked to play, so no
                // status change would say its server is gone
                if self.isServerGone { self.replaceStoppedStream() }
                // no status change is reported if the player never stopped "playing"
                self.closeAdvanceHoldIfPlaying()
            }
        }
    }

    // .playing alone could be left over from the previous item
    private func closeAdvanceHoldIfPlaying() {
        guard player.timeControlStatus == .playing,
              player.currentItem?.status == .readyToPlay
        else { return }
        noteTrackStart()
        closeAdvanceHold()
    }

    // once per item, when it is really playing
    private func noteTrackStart() {
        guard let item = player.currentItem, item !== startedItem,
              let hash = trackMap[item]
        else { return }
        startedItem = item
        playbackLog.record("track start \(PlaybackLog.trackID(hash))")
    }

    // Callers are on the main thread already, like the rest of this player's
    // state changes; the hop is for any that isn't.
    private func closeAdvanceHold() {
        let hold = advanceHold
        if Thread.isMainThread {
            MainActor.assumeIsolated { hold.close() }
        } else {
            DispatchQueue.main.async { hold.close() }
        }
    }
    
    public func pause() {
        playbackLog.record(isPaused ? "resume requested" : "pause requested")
        if isPaused {
            allowPlayback()
            forgetFailures()
            forgetUnreachableServer()
            loadStrandedQueue()
            isPaused = false
            self.startPlayer()
        } else {
            Log.d("calling pause isPaused \(isPaused)")
            isPaused = true
            self.player.pause()
        }
    }
    
    // Resume playback if paused or stopped from outside; harmless if playing. NOT a toggle (pause()
    // handles pausing) so it's safe to call after enqueuing a user-tapped track to
    // ensure playback actually starts even when the player was restored paused.
    public func resume() {
        playbackLog.record("resume requested")
        allowPlayback()
        forgetFailures()
        forgetUnreachableServer()
        loadStrandedQueue()
        if isPaused {
            isPaused = false
            self.startPlayer()
        } else if player.timeControlStatus == .paused, !player.items().isEmpty {
            cancelStallWatch()
            self.startPlayer()
        }
    }

    // With nothing loaded but tracks still queued (an advance that found nothing
    // playable at the time), load the next playable one so Play recovers; failing
    // that, a Play Forever pick. The item starts here if not paused; otherwise
    // un-pausing starts it.
    private func loadStrandedQueue() {
        guard player.items().isEmpty else { return }
        if !trackQueue.isEmpty { loadHead() }
        if player.items().isEmpty { loadPick() }
    }

    // The user asked to play: try the queue again with a clean slate.
    private func forgetFailures() {
        failuresInARow = 0
        automaticRetries = 0
    }

    private func releaseHold() {
        retryTask?.cancel()
        retryTask = nil
        heldProblem = nil
        heldPosition = nil
        resumeWhenReachable = false
    }

    // Load the queue head, continuing from where it failed if it was held.
    private func loadHead() {
        // the held position belongs to the head: not to a track loaded in its place
        let headPlays = trackQueue.first.map { trackFinder.track(forHash: $0) != nil } ?? false
        seekTime = isHeld && headPlays
            ? heldPosition.map { CMTime(seconds: $0, preferredTimescale: 600) } : nil
        serviceQueue()
    }

    // Hand the player the next queued track that resolves to a URL. Those that
    // don't (streams while offline), and streams while the server is unreachable,
    // are passed over and stay queued. False if nothing was loaded.
    @discardableResult
    fileprivate func serviceQueue() -> Bool {
        releaseHold()
        for index in trackQueue.indices {
            let nextTrack = trackQueue[index]
            if isServerUnreachable || isServerGone, isStream(nextTrack) { continue }
            if enqueue(sha1Hash: nextTrack, alwaysAdd: true) {
                // enqueue(alwaysAdd:) never touches trackQueue, so index holds
                trackQueue.remove(at: index)
                return true
            }
            Log.i("passing over queued track \(nextTrack): no playable URL for it now")
        }
        return false
    }

    // The next queued track, or else a pick. True if it was a pick.
    @discardableResult
    private func serviceQueueOrPick() -> Bool {
        if serviceQueue() { return false }
        if loadPick() { return true }
        // nothing left that plays without the server: wait for it after all
        if isServerUnreachable || isServerGone, !trackQueue.isEmpty {
            stopWaitingForServer()
            hold(trackQueue.removeFirst(), problem: .serverUnreachable, at: 0)
        }
        return false
    }

    // Load a Play Forever pick, if there is one. It may go in behind a finished or
    // skipped item that is about to be removed. True if it was loaded.
    @discardableResult
    private func loadPick() -> Bool {
        guard let pickSong else { return false }
        let bad = badTracks
        let downloadsOnly = isServerUnreachable || isServerGone
        guard let hash = MainActor.assumeIsolated({ pickSong(bad, downloadsOnly) })
        else { return false }
        playbackLog.record("play forever picked \(PlaybackLog.trackID(hash))")
        seekTime = nil   // a pick starts at the beginning
        return enqueue(sha1Hash: hash, alwaysAdd: true)
    }
    
    // AVFoundation posts this on its own thread, but everything the handler
    // touches is main-thread state: trackQueue/trackMap, AVPlayerItem creation in
    // play() (main-actor isolated, see trackMap's comment), and the local track
    // catalog behind trackFinder — hop over before touching any of it.
    private func playerDidFinishPlaying(note: Notification) async {
        let finishedBox = UncheckedSendableBox(note.object as? AVPlayerItem)
        await MainActor.run {
            self.advance(after: finishedBox.value)
        }
    }

    @MainActor
    func advance(after finished: AVPlayerItem?) {
        Log.d("playerDidFinishPlaying")

        // resolve the played track from the finished item itself (we drop it
        // from trackMap just below, and playingTrack can't be trusted here).
        // Other players' items post here too, and theirs must not advance
        // this queue: it may be held, or waiting to hear that its own item
        // failed.
        guard let finished,
              let hash = self.trackMap[finished]
        else { return }
        playbackLog.record("track end \(PlaybackLog.trackID(hash))")
        advanceHold.open()
        self.forgetFailures()
        // the server can stream after all
        if (finished.asset as? AVURLAsset)?.url.isFileURL == false { streamRetries = 0 }
        do {
            try self.historyWriter.writePlay(of: hash, at: Date())
        } catch {
            Log.d("coudn't write history: \(error)")
        }

        // Refill from the doghouse queue while the finished item is still there,
        // so the player is never empty in between. Unless a play() already
        // slipped an item in during the finish-to-hop gap (then that is the
        // next one, and a second insert would break the one-item invariant for
        // good).
        var loaded = false
        if player.items().allSatisfy({ $0 === finished }) {
            seekTime = nil   // it was meant for the track that just ended
            serviceQueueOrPick()
            loaded = player.items().contains { $0 !== finished }
        }

        // Then drop the finished item, which advances to the next if it is still
        // the current one. Not advanceToNextItem(): had the player moved on by
        // itself, that would skip the new track. With nothing behind it this
        // empties the player. Its gain tap is torn down with it and nothing
        // looks up a played item again.
        player.remove(finished)
        forget(finished)

        // A track just played to its end, so keep playing the next one.
        // serviceQueue() enqueues it, but play()'s `if !isPaused` gate can
        // leave it sitting silently at position NaN (auto-advance, unlike a
        // user tap, never calls resume()). Setting isPaused fires
        // startPlayer() via its didSet and keeps play/pause state correct.
        if loaded {
            isPaused = false
        }

        // Otherwise it stays open until the next track is playing.
        if player.items().isEmpty || isPaused {
            closeAdvanceHold()
        } else {
            closeAdvanceHoldIfPlaying()
        }
    }

    private func playerDidFailToPlay(note: Notification) async {
        let failedBox = UncheckedSendableBox(note.object as? AVPlayerItem)
        let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
        await MainActor.run {
            if let failed = failedBox.value {
                self.itemDidFail(failed, error: error)
            }
        }
    }

    private func itemDidLoad(_ item: AVPlayerItem) {
        guard trackMap[item] != nil else { return }
        failuresInARow = 0
        MainActor.assumeIsolated { closeAdvanceHoldIfPlaying() }
        applyPendingSeek()
    }

    // A bad file is dropped and the queue moves on, else it stays the single
    // doghouse item forever. A stream that failed for any other reason is kept
    // at the head of the queue and the player pauses: dropping it would empty
    // the whole queue in under a second once the server is gone. Both failure
    // signals can arrive for one item, and other players' items post here too:
    // only an item still in trackMap counts. No play history is written for it.
    @MainActor
    func itemDidFail(_ item: AVPlayerItem, error: Error? = nil) {
        guard let hash = trackMap[item] else { return }
        let error = item.error ?? error
        // not the track's fault: rebuildPlayer() loads it again
        if PlaybackFailure.isMediaServicesReset(error) { return }
        Log.w("couldn't play \(hash): \(String(describing: error))")
        playbackLog.record("track failed \(PlaybackLog.trackID(hash)): \(PlaybackLog.describe(error))")

        let isStream = (item.asset as? AVURLAsset)?.url.isFileURL == false
        // an item that never got to its position still has it
        let pending = player.items().first === item ? seekTime : nil
        let position = CMTimeGetSeconds(pending ?? item.currentTime())
        player.remove(item)
        forget(item)

        // downloaded meanwhile: whatever was wrong with the stream, play the file
        let hasFile = isStream && isDownload(hash)
        let keep = isStream && !PlaybackFailure.isBadTrack(error)
        guard player.items().isEmpty else {
            // something else got loaded first; still don't lose the stream
            if keep || hasFile { trackQueue.insert(hash, at: 0) }
            return
        }
        seekTime = nil   // any pending seek was meant for the failed track

        if hasFile {
            loadFile(hash, at: position)
            return
        }
        if keep {
            if isServerGone {
                passOver(hash, at: position)
            } else {
                holdOrPlayWithoutServer(hash, at: position)
            }
            return
        }
        badTracks.insert(hash)
        failuresInARow += 1
        if failuresInARow >= Self.maxFailuresInARow {
            hold(hash, problem: .repeatedFailures, at: position)
            return
        }
        serviceQueueOrPick()
        if player.items().isEmpty {
            closeAdvanceHold()
        } else if !isPaused {
            startPlayer()
        }
    }

    @MainActor
    private func holdOrPlayWithoutServer(_ hash: String, at position: TimeInterval) {
        trackQueue.insert(hash, at: 0)
        if playWithoutServer() { return }
        trackQueue.removeFirst()
        hold(hash, problem: .serverUnreachable, at: position)
    }

    // Play Forever: load what needs no server, a queued download first and else a
    // picked one, leaving play/pause alone. False, with nothing changed, if Play
    // Forever is off or there is no such thing.
    @MainActor
    private func playWithoutServer() -> Bool {
        guard isPlayForeverOn?() == true else { return false }
        let wasUnreachable = isServerUnreachable
        isServerUnreachable = true
        if trackQueue.contains(where: isDownload) {
            seekTime = nil
            serviceQueue()
        } else if !loadPick() {
            isServerUnreachable = wasUnreachable
            return false
        }
        waitForServer()
        if player.items().isEmpty { closeAdvanceHold() }
        return true
    }

    // Poll with a growing delay until the server answers, then only forget that
    // it was unreachable: the streams are tried when their turn comes. Stops
    // asking, staying on downloads, once it has answered a few times and still
    // no stream played.
    private func waitForServer() {
        serverPollTask?.cancel()
        guard let serverIsReachable, streamRetries < Self.maxAutomaticRetries else { return }
        let firstDelay = retryDelay * (1 << streamRetries)
        let maxDelay = retryDelay * 30
        serverPollTask = Task { @MainActor [weak self] in
            var delay = firstDelay
            while !Task.isCancelled {
                try? await Task.sleep(for: delay)
                delay = min(delay * 2, maxDelay)
                guard !Task.isCancelled, await serverIsReachable() else { continue }
                guard !Task.isCancelled, let self else { return }
                self.streamRetries += 1
                self.playbackLog.record("server answers again: queued streams can play")
                self.isServerUnreachable = false
                return
            }
        }
    }

    private func stopWaitingForServer() {
        serverPollTask?.cancel()
        serverPollTask = nil
        isServerUnreachable = false
    }

    // A clean slate: on Play, Clear Queue and switching Play Forever off.
    private func forgetUnreachableServer() {
        stopWaitingForServer()
        streamRetries = 0
    }

    private func isStream(_ hash: String) -> Bool {
        trackFinder.track(forHash: hash)?.1.isFileURL == false
    }

    private func isDownload(_ hash: String) -> Bool {
        trackFinder.track(forHash: hash)?.1.isFileURL == true
    }

    // Switching on with a track held for the server goes on without it, paused
    // only if something other than the hold paused it. Otherwise it starts a
    // song if nothing is loaded.
    @MainActor
    func playForeverChanged(isOn: Bool) {
        if !isOn {
            forgetUnreachableServer()
        } else if playbackProblem == .serverUnreachable {
            let shouldPlay = resumeWhenReachable
            if playWithoutServer(), shouldPlay { isPaused = false }
        } else if hasNothingLoaded {
            resume()
        }
    }

    private func hold(_ hash: String, problem: PlaybackProblem, at position: TimeInterval) {
        let wasPlaying = !isPaused
        playbackLog.record("held \(PlaybackLog.trackID(hash)): \(problem)")
        trackQueue.insert(hash, at: 0)
        heldProblem = problem
        heldPosition = position.isFinite && position > 0 ? position : nil
        isPaused = true
        levelMeter.reset()
        resumeWhenReachable = wasPlaying
        // offline there is nothing to ask: downloadsChanged() carries on
        if problem == .serverUnreachable && !isServerGone {
            retryWhenReachable()
        }
    }

    // Poll with a growing delay until the server answers, then load the held
    // track again. Gives up after a few retries that still didn't load it, since
    // the server answering doesn't promise the stream will work.
    private func retryWhenReachable() {
        retryTask?.cancel()
        guard let serverIsReachable, automaticRetries < Self.maxAutomaticRetries else { return }
        let firstDelay = retryDelay * (1 << automaticRetries)
        let maxDelay = retryDelay * 30
        retryTask = Task { @MainActor [weak self] in
            var delay = firstDelay
            while !Task.isCancelled {
                try? await Task.sleep(for: delay)
                delay = min(delay * 2, maxDelay)
                guard !Task.isCancelled, await serverIsReachable() else { continue }
                guard !Task.isCancelled, let self else { return }
                if self.retryHeldTrack() { return }
            }
        }
    }

    // False if the held track can't be tried yet.
    private func retryHeldTrack() -> Bool {
        // offline mode has no URL for a streamed track; loading would drop it
        guard isHeld, let head = trackQueue.first,
              trackFinder.track(forHash: head) != nil
        else { return !isHeld }
        let shouldPlay = resumeWhenReachable
        automaticRetries += 1
        playbackLog.record("automatic retry \(automaticRetries) of held \(PlaybackLog.trackID(head))")
        loadHead()
        if shouldPlay { isPaused = false }
        return true
    }

    // MARK: - the server gone: what is downloaded plays on

    // The app has gone offline and the server can't be streamed from. A stream
    // still playing what it has buffered is left until it stops.
    @MainActor
    func serverWasLost() {
        if !isServerGone { playbackLog.record("server lost: playing downloads only") }
        isServerGone = true
        retryTask?.cancel()
        retryTask = nil
        if isHeld {
            downloadsChanged()
        } else {
            replaceStoppedStream()
        }
    }

    // Back online.
    func serverIsBack() {
        guard isServerGone else { return }
        isServerGone = false
        if isHeld && heldProblem == .serverUnreachable { retryWhenReachable() }
    }

    // More (or fewer) tracks are downloaded. A held track whose file has arrived
    // is loaded, and plays if it was going to.
    @MainActor
    func downloadsChanged() {
        if isHeld {
            guard heldProblem == .serverUnreachable, let head = trackQueue.first else { return }
            let shouldPlay = resumeWhenReachable
            if isDownload(head) {
                let position = heldPosition ?? 0
                trackQueue.removeFirst()
                releaseHold()
                loadFile(head, at: position)
            } else if isServerGone, trackQueue.contains(where: isDownload) {
                seekTime = nil
                serviceQueue()
            } else {
                return
            }
            if shouldPlay { isPaused = false }
        } else if isServerGone, player.items().isEmpty {
            // wanting to play, with nothing that could be
            if !isPaused { serviceQueue() }
        } else if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            replaceStoppedStream()
        }
    }

    // The current item is a stream that isn't playing. Its file takes over at
    // the same position. With no file and no server the next download plays,
    // and this track stays queued; a paused one is left until asked to play.
    @MainActor
    private func replaceStoppedStream() {
        guard let item = player.items().first, let hash = trackMap[item],
              (item.asset as? AVURLAsset)?.url.isFileURL == false,
              isPaused || player.timeControlStatus != .playing
        else { return }
        let hasFile = isDownload(hash)
        // enough buffered to play on is not stopped
        guard hasFile || (isServerGone && !isPaused && !item.isPlaybackLikelyToKeepUp)
        else { return }
        let position = playingTrackPosition ?? 0
        player.remove(item)
        forget(item)
        seekTime = nil
        if hasFile {
            loadFile(hash, at: position)
        } else {
            passOver(hash, at: position)
        }
    }

    // Changing items on our own must not make sound during an interruption or
    // after the output route was lost.
    private func stayQuietIfNotAllowed() {
        if !isPaused, isInterrupted || isOutputRouteLost { isPaused = true }
    }

    // Load a downloaded track at `position`, leaving play/pause alone.
    @MainActor
    private func loadFile(_ hash: String, at position: TimeInterval) {
        stayQuietIfNotAllowed()
        cancelStallWatch()
        guard let (_, url) = trackFinder.track(forHash: hash) else { return }
        playbackLog.record("loading the file of \(PlaybackLog.trackID(hash))")
        if !isPaused { advanceHold.openIfClosed() }
        // a playing player would start the item before its seek
        player.pause()
        seekTime = position.isFinite && position > 0
            ? CMTime(seconds: position, preferredTimescale: 1_000_000) : nil
        _ = enqueue(sha1Hash: hash, alwaysAdd: true, preparedAsset: handoffAsset(for: url))
        startExactly()
    }

    // Put a stream that can't be had back at the head of the queue and play the
    // next track that can be; with none, it is held.
    @MainActor
    private func passOver(_ hash: String, at position: TimeInterval) {
        stayQuietIfNotAllowed()
        trackQueue.insert(hash, at: 0)
        serviceQueueOrPick()
        if isHeld, trackQueue.first == hash, position.isFinite, position > 0 {
            heldPosition = position
        }
        if player.items().isEmpty {
            closeAdvanceHold()
        } else if !isPaused {
            startPlayer()
        }
    }

    public func shuffleQueue() {
        // a held track is trackQueue[0] and is shown as current: it stays there,
        // or its position would be applied to another track
        if isHeld {
            trackQueue[1...].shuffle()
        } else {
            trackQueue.shuffle()
        }
    }

    // Live "audition": change the CURRENT track's gain right now (its tap picks it
    // up on the next audio buffer). Overrides the AudioPlayerType no-op default.
    public func setLivePlaybackGain(decibels: Double) {
        guard let item = player.currentItem, let gain = gain(for: item) else { return }
        gain.setDecibels(decibels)
    }
}
