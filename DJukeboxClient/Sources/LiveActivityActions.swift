import Foundation
import DJukeboxCommon
import DJukeboxLiveActivityShared

// The slice of ServerBrowser the live activity's mode toggle needs, so tests
// can fake it.
@MainActor
protocol LiveActivityBrowsing: AnyObject {
    var playbackMode: PlaybackMode { get }
    func switchToLocal()
    func switchToServer() async -> PlaybackMode
}

extension ServerBrowser: LiveActivityBrowsing {}

// What the lock-screen buttons do (platform neutral so it is unit-testable). Runs in the app process (the intents are
// compiled into the app target); the extension never sets the registry handler.
@MainActor
public final class LiveActivityActions: LiveActivityActionHandling {

    // The active queue's connected fetcher, or nil if none shows up in time.
    typealias FetcherProvider = @MainActor () async -> TrackFetcher?

    private let browser: any LiveActivityBrowsing
    private let fetcherProvider: FetcherProvider
    // push a fresh state to the activity right away
    private let didAct: @MainActor () -> Void
    private let now: () -> Date

    static let playUntilSpan: TimeInterval = 3600

    init(browser: any LiveActivityBrowsing,
         fetcherProvider: @escaping FetcherProvider,
         didAct: @escaping @MainActor () -> Void = {},
         now: @escaping () -> Date = Date.init)
    {
        self.browser = browser
        self.fetcherProvider = fetcherProvider
        self.didAct = didAct
        self.now = now
    }

    // MARK: - LiveActivityActionHandling

    public func playPause() async {
        guard let fetcher = await fetcherProvider() else {
            Log.w("live activity: no connected client for play/pause")
            return
        }
        guard let player = activePlayer(of: fetcher) else { return }
        let live = await freshQueue(fetcher, player)
        do {
            if live.map({ !$0.tracks.isEmpty }) ?? (fetcher.currentTrack != nil) {
                // guarded: pausing the local player twice would resume it
                if isPaused(fetcher, live) {
                    _ = try await player.resumePlaying()
                } else {
                    _ = try await player.pausePlaying()
                }
            } else {
                let queue = try await player.playUntil(
                    date: now().addingTimeInterval(Self.playUntilSpan))
                let paused: Bool
                switch fetcher.queueType {
                case .local: paused = player.isPaused
                case .remote: paused = queue.isPaused
                }
                if paused {
                    _ = try await player.resumePlaying()
                }
            }
        } catch {
            fetcher.report("Couldn't play or pause", error)
        }
        await finish(fetcher, player)
    }

    public func stop() async {
        guard let fetcher = await fetcherProvider() else {
            Log.w("live activity: no connected client for stop")
            return
        }
        guard let player = activePlayer(of: fetcher) else { return }
        let live = await freshQueue(fetcher, player)
        let playingHash = live != nil ? live?.tracks.first?.SHA1 : fetcher.currentTrack?.SHA1
        // Left on, it would answer the skip with another song. Unless it is
        // known to be off, pause afterwards too.
        var mayPlayOn = live == nil
        if fetcher.playForever == true {
            do {
                try await player.setPlayForever(false)
            } catch {
                mayPlayOn = true
                fetcher.report("Couldn't switch off Play Forever", error)
            }
        }
        do {
            _ = try await player.clearPlayingQueue()
            if let playingHash {
                // index -1 means "the playing track", which skips it on both queues
                _ = try await player.stopPlayingTrack(withHash: playingHash, atIndex: -1)
            }
        } catch {
            fetcher.report("Couldn't stop playing", error)
        }
        // the local player's pause toggles
        if mayPlayOn, fetcher.queueType == .remote || !player.isPaused {
            do {
                _ = try await player.pausePlaying()
            } catch {
                fetcher.report("Couldn't pause", error)
            }
        }
        await finish(fetcher, player)
    }

    public func refresh() async {
        guard let fetcher = await fetcherProvider() else {
            Log.w("live activity: no connected client for refresh")
            return
        }
        guard let player = activePlayer(of: fetcher) else { return }
        await finish(fetcher, player)
    }

    public func setMode(local: Bool) async {
        guard let fetcher = await fetcherProvider() else {
            Log.w("live activity: no connected client for mode switch")
            return
        }
        if local {
            browser.switchToLocal()
        } else {
            // the lock screen also says local when only the queue shown is
            let showingOwnQueue = browser.playbackMode == .server && fetcher.queueType == .local
            if await browser.switchToServer() != .server {
                // the failed search may have replaced the client, and its fetcher
                let current = await fetcherProvider() ?? fetcher
                current.report("Couldn't reach the server; still playing on this device")
            } else if showingOwnQueue {
                await showServerQueue(of: fetcher)
            }
        }
        didAct()
    }

    // MARK: - helpers

    // as switching back from offline does: silence this device, show the server's
    private func showServerQueue(of fetcher: TrackFetcher) async {
        if let own = fetcher.queues[.local], !own.isPaused {
            do {
                _ = try await own.pausePlaying()
            } catch {
                fetcher.report("Couldn't pause", error)
            }
        }
        fetcher.selectQueue(.remote)
    }

    private func activePlayer(of fetcher: TrackFetcher) -> AsyncAudioPlayerType? {
        fetcher.queues[fetcher.queueType]
    }

    // The fetcher's state can be empty (fresh connection) or stale (missed
    // stream frames), so read the queue first. nil if that fails.
    private func freshQueue(_ fetcher: TrackFetcher, _ player: AsyncAudioPlayerType) async -> PlayingQueue? {
        do {
            let queue = try await player.listPlayingQueue()
            fetcher.update(playingQueue: queue)
            return queue
        } catch {
            Log.w("live activity: could not read the queue, using cached state: \(error)")
            return nil
        }
    }

    private func isPaused(_ fetcher: TrackFetcher, _ live: PlayingQueue?) -> Bool {
        switch fetcher.queueType {
        case .local: return fetcher.queues[.local]?.isPaused ?? true
        // the queue just read is newer than anything cached
        case .remote: return (live ?? fetcher.playingQueue)?.isPaused ?? true
        }
    }

    // Reads the queue back and publishes it now, rather than waiting for the
    // next stream frame (the app may be suspended between taps).
    private func finish(_ fetcher: TrackFetcher, _ player: AsyncAudioPlayerType) async {
        if let queue = try? await player.listPlayingQueue() {
            fetcher.update(playingQueue: queue)
        } else {
            fetcher.refreshQueue()
        }
        didAct()
    }
}
