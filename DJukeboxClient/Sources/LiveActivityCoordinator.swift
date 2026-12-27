#if os(iOS) && canImport(ActivityKit)
import ActivityKit
import Combine
import Foundation
import DJukeboxCommon
import DJukeboxLiveActivityShared

// Starts the lock-screen live activity and keeps it in step with playback.
// Owned by AppPlayback (not Client): clients are replaced on every scan or
// reconnect, the activity must survive that.
@MainActor
public final class LiveActivityCoordinator: LiveActivityObserver {

    private weak var browser: ServerBrowser?
    private weak var attachedFetcher: TrackFetcher?
    private var cancellables = Set<AnyCancellable>()
    private var activity: Activity<DJukeboxActivityAttributes>?
    private var lastState: DJukeboxActivityContentState?
    // updates reach the activity in the order they were made
    private let pushes = SerialTaskChain()
    // leaves each activity's push token with the connected server
    private let relay = LiveActivityTokenRelay()
    // per activity id: the tasks watching its push token and its end
    private var observers: [String: [Task<Void, Never>]] = [:]

    init(browser: ServerBrowser) {
        self.browser = browser
        browser.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                if case .connected(let client) = state {
                    self?.attach(to: client.trackFetcher)
                    let server = client.serverConnection.hasServer
                        ? client.serverConnection as? any LiveActivityTokenServing : nil
                    guard let self else { return }
                    Task { await self.relay.serverChanged(server) }
                }
                self?.refresh()
            }
            .store(in: &cancellables)
        browser.$serverAvailability
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
        adoptExistingActivity()
    }

    // Picks up an activity that outlives the app process (a background launch
    // has no scene, so appBecameActive() never runs). Ends any extras.
    @discardableResult
    private func adoptExistingActivity() -> Bool {
        let existing = Activity<DJukeboxActivityAttributes>.activities
        guard let first = existing.first else { return false }
        if activity?.id != first.id {
            activity = first
            lastState = nil
        }
        observe(first)
        let extraIDs = existing.dropFirst().map(\.id)
        if !extraIDs.isEmpty {
            Task { await Self.end(ids: extraIDs) }
        }
        return true
    }

    private func attach(to fetcher: TrackFetcher) {
        attachedFetcher?.liveActivityObserver = nil
        fetcher.liveActivityObserver = self
        attachedFetcher = fetcher
    }

    func trackFetcherDidChange(_ fetcher: TrackFetcher) {
        guard fetcher === attachedFetcher else { return }
        refresh()
    }

    // Watches an activity's push token (sent to the server) and its end (token
    // removed from the server). Once per activity.
    private func observe(_ activity: Activity<DJukeboxActivityAttributes>) {
        let id = activity.id
        guard observers[id] == nil else { return }
        let tokenTask = Task { [weak self] in
            if let current = activity.pushToken {
                await self?.relay.tokenUpdated(activityId: id, token: Self.hex(current))
            }
            for await data in activity.pushTokenUpdates {
                await self?.relay.tokenUpdated(activityId: id, token: Self.hex(data))
            }
        }
        let stateTask = Task { [weak self] in
            for await state in activity.activityStateUpdates {
                if state == .ended || state == .dismissed {
                    await self?.activityDidEnd(id)
                    return
                }
            }
        }
        observers[id] = [tokenTask, stateTask]
    }

    private func activityDidEnd(_ id: String) async {
        for task in observers[id] ?? [] { task.cancel() }
        observers[id] = nil
        if activity?.id == id {
            activity = nil
            lastState = nil
        }
        await relay.activityEnded(activityId: id)
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    // Called when the scene becomes active, the only place an activity can be
    // requested.
    public func appBecameActive() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if adoptExistingActivity() {
            // started without push (an older build): end it and ask again, so
            // the server can update it
            if let old = activity, old.pushToken == nil {
                let id = old.id
                activity = nil
                lastState = nil
                Task {
                    await Self.end(ids: [id])
                    await self.activityDidEnd(id)
                    self.startActivity()
                    self.refresh()
                }
                return
            }
        } else if activity == nil || activity?.activityState != .active {
            startActivity()
        }
        refresh()
    }

    private func startActivity() {
        let state = currentState()
        do {
            let new = try Activity.request(
                attributes: DJukeboxActivityAttributes(),
                content: .init(state: state, staleDate: staleDate(for: state)),
                pushType: .token)
            activity = new
            lastState = state
            observe(new)
        } catch {
            Log.e("could not start live activity: \(error)")
        }
    }

    private func currentState() -> DJukeboxActivityContentState {
        let fetcher = attachedFetcher
        let mode = currentMode
        let paused: Bool
        if let fetcher {
            switch fetcher.queueType {
            case .local: paused = fetcher.queues[.local]?.isPaused ?? true
            case .remote: paused = fetcher.playingQueue?.isPaused ?? true
            }
        } else {
            paused = true
        }
        let track = fetcher?.currentTrack
        let position = fetcher?.progressBarLevel?.level
            ?? fetcher?.audioPlayer.player?.playingTrackPosition
        let duration = track?.timeInterval ?? fetcher?.playingQueue?.playingTrackDuration
        let nextTrack = fetcher?.pendingTracks.first
        return LiveActivityMapping.contentState(
            title: track?.Title, artist: track?.Artist, album: track?.Album,
            isPaused: paused, position: position, duration: duration,
            mode: mode, availability: browser?.serverAvailability ?? .unknown,
            nextTitle: nextTrack?.Title, nextArtist: nextTrack?.Artist,
            nextAlbum: nextTrack?.Album, nextDuration: nextTrack?.timeInterval,
            now: Date())
    }

    private var currentMode: PlaybackMode {
        LiveActivityMapping.mode(browser: browser?.playbackMode ?? .local,
                                 shownQueue: attachedFetcher?.queueType)
    }

    private func staleDate(for state: DJukeboxActivityContentState) -> Date? {
        state.staleDate
    }

    // Push the current state now (after a lock-screen button tap).
    func refreshNow() { refresh() }

    private func refresh() {
        // Local mode takes the push tokens off the server (and Server mode puts
        // them back); the relay ignores repeats.
        let local = currentMode == .local
        Task { await relay.modeChanged(local: local) }
        if activity == nil { adoptExistingActivity() }
        guard let activity else { return }
        let state = currentState()
        guard LiveActivityMapping.shouldUpdate(from: lastState, to: state) else { return }
        lastState = state
        let content = ActivityContent(state: state, staleDate: staleDate(for: state))
        let id = activity.id
        pushes.add { await Self.push(id: id, content: content) }
    }

    // Nonisolated so the (non-Sendable) Activity values never cross actors.
    private nonisolated static func end(ids: [String]) async {
        for a in Activity<DJukeboxActivityAttributes>.activities where ids.contains(a.id) {
            await a.end(nil, dismissalPolicy: .immediate)
        }
    }

    private nonisolated static func push(
        id: String, content: ActivityContent<DJukeboxActivityAttributes.ContentState>
    ) async {
        for a in Activity<DJukeboxActivityAttributes>.activities where a.id == id {
            await a.update(content)
        }
    }
}
#endif
