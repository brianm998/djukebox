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
    private var pending: Task<Void, Never>?

    init(browser: ServerBrowser) {
        self.browser = browser
        browser.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                if case .connected(let client) = state {
                    self?.attach(to: client.trackFetcher)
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

    // Called when the scene becomes active.
    public func appBecameActive() {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if adoptExistingActivity() {
        } else if activity == nil || activity?.activityState != .active {
            let state = currentState()
            do {
                activity = try Activity.request(
                    attributes: DJukeboxActivityAttributes(),
                    content: .init(state: state, staleDate: staleDate(for: state)),
                    pushType: nil)
                lastState = state
            } catch {
                Log.e("could not start live activity: \(error)")
            }
        }
        refresh()
    }

    private func currentState() -> DJukeboxActivityContentState {
        let fetcher = attachedFetcher
        let mode: PlaybackMode = browser?.playbackMode ?? .local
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

    // In server mode the app is suspended in the background and cannot update,
    // so let the activity go stale shortly after the track should have ended.
    private func staleDate(for state: DJukeboxActivityContentState) -> Date? {
        guard state.mode == .server, state.isPlaying, let end = state.trackEnd else { return nil }
        return state.next != nil ? end : end.addingTimeInterval(5)
    }

    // Push the current state now (after a lock-screen button tap).
    func refreshNow() { refresh() }

    private func refresh() {
        if activity == nil { adoptExistingActivity() }
        guard let activity else { return }
        let state = currentState()
        guard LiveActivityMapping.shouldUpdate(from: lastState, to: state) else { return }
        lastState = state
        let content = ActivityContent(state: state, staleDate: staleDate(for: state))
        let id = activity.id
        pending = Task { await Self.push(id: id, content: content) }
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
