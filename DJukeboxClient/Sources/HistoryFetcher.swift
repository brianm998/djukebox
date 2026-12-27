import Foundation
import SwiftUI
import DJukeboxCommon

// this is a view model used to update SwiftUI
public class HistoryEntry: Comparable, Identifiable, Hashable {
    let track: AudioTrack
    let when: Date
    let playedFully: Bool

    public init(track: AudioTrack,
                when: Date,
                playedFully: Bool)
    {
        self.track = track
        self.when = when
        self.playedFully = playedFully
    }
    
    public var id: HistoryEntry { self }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(track.SHA1)
        hasher.combine(playedFully)
        hasher.combine(when)
    }

    public static func < (lhs: HistoryEntry, rhs: HistoryEntry) -> Bool {
        if lhs.when != rhs.when { return lhs.when < rhs.when }
        // Dictionary iteration can change between merges with tied timestamps.
        if lhs.track.SHA1 != rhs.track.SHA1 { return lhs.track.SHA1 < rhs.track.SHA1 }
        return !lhs.playedFully && rhs.playedFully
    }
    
    public static func == (lhs: HistoryEntry, rhs: HistoryEntry) -> Bool {
        return lhs.track.SHA1 == rhs.track.SHA1 && lhs.when == rhs.when && lhs.playedFully == rhs.playedFully
    }
}

enum HistoryChange: Equatable {
    case immediate
    case plays(Int)
    case range(Int)

    func animation(_ motion: Motion) -> Animation? {
        switch self {
        case .immediate: nil
        case .plays(let count): motion.move(count: count)
        case .range(let count): count <= Motion.moveLimit ? motion.normal : nil
        }
    }
}

// @MainActor: a SwiftUI view model. AsyncAudioPlayer's hasPlay/hasSkip lookups
// are now `await`ed (both call sites are already async throws), so there's no
// non-isolated synchronous call-in left that would block this from being
// main-actor-isolated. See the client concurrency note in AsyncAudioPlayer.
@MainActor
public class HistoryFetcher: ObservableObject {
    // Only the visible rows and range drive the view. A merge can repeat old events.
    var all = PlayingHistory()
    @Published var recent: [HistoryEntry] = []

    private(set) var change = HistoryChange.immediate
    private var previousQueue: PlayingQueueType?

    @Published var recentHistoryDurationSeconds: Double = 30*60*12 {
        didSet(oldValue) {
            self.updateRecent(rangeChanged: true)   // show what we already have right away
            self.lastUpdateTime = nil
            self.refresh(rangeChanged: true)
        }
    }

    func decrementHistoryAge() {
        let shorter = max(0, self.recentHistoryDurationSeconds - 60*60)
        // setting it refetches the whole history, so not when already at zero
        if shorter != self.recentHistoryDurationSeconds {
            self.recentHistoryDurationSeconds = shorter
        }
    }

    func incrementHistoryAge() {
        self.recentHistoryDurationSeconds += 60*60
    }
    
    let server: ServerType
    // weak: the local player (owned by TrackFetcher) holds this object strongly
    weak var trackFetcher: TrackFetcher?
    
    // when the last successful fetch from the server was started; nil means
    // the next one asks for the whole history
    var lastUpdateTime: Date?
    // the latest fetch; each one waits for the one before it
    private(set) var refreshTask: Task<Void, Never>?

    // plays/skips made here that the server hasn't accepted yet
    let pendingHistory: LocalDatabase?

    public init(withServer server: ServerType,
                trackFetcher: TrackFetcher,
                pendingHistory: LocalDatabase? = nil) {
        self.server = server
        self.trackFetcher = trackFetcher
        self.pendingHistory = pendingHistory
        trackFetcher.onCatalogUpdate = { [weak self] in self?.updateRecent() }
        refresh()
    }

    public func hasPlay(for hash: String) -> Bool {
        return self.all.plays[hash] != nil
            || pendingHistory?.hasPendingHistory(sha1: hash, fullyPlayed: true) == true
    }
    
    public func hasSkip(for hash: String) -> Bool {
        return self.all.skips[hash] != nil
            || pendingHistory?.hasPendingHistory(sha1: hash, fullyPlayed: false) == true
    }
    
    /// The time of the latest play or skip of every track that has one,
    /// including those not yet uploaded.
    func lastHeard() -> [String: Double] {
        var latest = pendingHistory?.latestPendingHistoryTimes() ?? [:]
        for events in [all.plays, all.skips] {
            for (hash, times) in events {
                guard let time = times.max() else { continue }
                latest[hash] = max(latest[hash] ?? time, time)
            }
        }
        return latest
    }

    func updateRecent(rangeChanged: Bool = false, initial: Bool = false) {
        let previousHistoryDate = Date(timeIntervalSinceNow: -self.recentHistoryDurationSeconds)
        let recent = self.all.recentHistory(startingAt: previousHistoryDate)

        var history: [HistoryEntry] = []

        for (track, times) in recent.plays {
            if let audioTrack = trackFetcher?.trackMap[track] { // XXX global trackFetcher
                for time in times {
                    history.append(HistoryEntry(track: audioTrack,
                                                when: Date(timeIntervalSince1970: time),
                                                playedFully: true))
                }
            }
        }
        for (track, times) in recent.skips {
            if let audioTrack = trackFetcher?.trackMap[track] { // XXX global trackFetcher
                for time in times {
                    history.append(HistoryEntry(track: audioTrack,
                                                when: Date(timeIntervalSince1970: time),
                                                playedFully: false))
                }
            }
        }
        history.sort(by: >) // most recent first
        let queue = trackFetcher?.queueType
        let reset = initial || previousQueue == nil || previousQueue != queue
        // The catalog and history can arrive in either order at startup.
        if !history.isEmpty || previousQueue != nil || (initial && recent.plays.isEmpty && recent.skips.isEmpty) {
            previousQueue = queue
        }
        guard history != self.recent else { return }
        if reset {
            change = .immediate
        } else {
            let count = Set(history).symmetricDifference(self.recent).count
            change = rangeChanged ? .range(count) : .plays(count)
        }
        self.recent = history
    }

    // Apply an incremental history slice pushed over the /stream socket (the server
    // sends the new events whenever a play/skip is recorded), replacing the polling
    // that used to run every second. Merge (not replace): the socket only carries
    // recent deltas; the full history was loaded once by refresh() at init.
    public func ingest(_ history: PlayingHistory) {
        // lastUpdateTime stays: the socket only carries recent events, so after
        // a gap the next refresh() still has to ask for everything since then
        self.all = self.all.merge(with: history)
        self.updateRecent()
    }

    // A play/skip made here has reached the server. The /stream push only carries
    // recently timed events, so one uploaded long after it happened would otherwise
    // be missing from this view once it's no longer pending.
    func noteUploaded(_ entry: ServerHistoryEntry) {
        let events = [entry.hash: [Double(entry.time)]]
        self.all = self.all.merge(with: PlayingHistory(plays: entry.fullyPlayed ? events : [:],
                                                       skips: entry.fullyPlayed ? [:] : events))
        self.updateRecent()
    }

    public func refresh() {
        // Startup or reconnect. A socket push may beat the fetch response.
        previousQueue = nil
        refresh(rangeChanged: false)
    }

    private func refresh(rangeChanged: Bool) {
        // Offline / local-only: there is no server history to fetch, so don't
        // fire a request that can only fail and log noise at startup.
        guard server.hasServer else { return }
        refreshTask = Task { [previous = refreshTask] in
            // one at a time, so this asks from where the previous one got to
            // (or for everything, if that was the first one and it failed)
            await previous?.value
            let started = Date()
            do {
                let history: PlayingHistory
                if let lastUpdateTime = self.lastUpdateTime {
                    let historyOverlapDuration: Double = 300
                    let since = Int(lastUpdateTime.timeIntervalSince1970 - historyOverlapDuration)
                    history = try await server.listHistory(since: since)
                } else {
                    history = try await server.listHistory()
                }
                // merge (not replace): a socket delta may have already landed
                self.all = self.all.merge(with: history)
                self.lastUpdateTime = started
                self.updateRecent(rangeChanged: rangeChanged, initial: !rangeChanged)
            } catch {
                Log.w("could not refresh history: \(error)")
            }
        }
    }
}
