import Foundation
import Observation
import DJukeboxCommon

// Platform-neutral content for the CarPlay screens (no `import CarPlay`, so it
// builds and is unit-tested on macOS). The iOS adapter turns these values into
// CPListTemplate / CPListItem. Only downloaded (cached) tracks are shown: in the
// car the server is out of reach.

public enum CarPlayMode: Equatable, Sendable {
    case parked
    case driving

    public static func from(listsLimited: Bool) -> Self {
        listsLimited ? .driving : .parked
    }

    // Leave the user's navigation alone when only other limits change.
    public func transition(listsLimited: Bool) -> Self? {
        let next = Self.from(listsLimited: listsLimited)
        return next == self ? nil : next
    }
}

// CarPlay allows an audio app five templates on the stack, the tab bar included,
// and raises an exception on a push past that.
public enum CarPlayPushPlan: Equatable, Sendable {
    case push, popToRootThenPush

    public static let maxStackDepth = 5

    // stackDepth is interfaceController.templates.count before the push
    public static func plan(stackDepth: Int, limit: Int = maxStackDepth) -> Self {
        stackDepth < limit ? .push : .popToRootThenPush
    }
}

// How to get Now Playing on screen. CarPlay won't take a template that is
// already in the stack a second time.
public enum CarPlayNowPlayingPlan: Equatable, Sendable {
    case stay, popTo, push

    public static func plan(isOnTop: Bool, isInStack: Bool) -> Self {
        isOnTop ? .stay : isInStack ? .popTo : .push
    }
}

// What came of an action, and what the adapter should do about it.
public struct CarPlayOutcome: Equatable, Sendable {
    // false if nothing was done
    public let succeeded: Bool
    // music was started, and pause and skip are on the Now Playing screen
    public let showNowPlaying: Bool
}

public enum CarPlayDestination: Equatable, Sendable {
    case actions, playFor, playUntil
    case letters                                  // letter index of artists
    case artists(letter: String)
    case albums(artist: String)
    case tracks(artist: String, album: String?)   // nil album = singles
}

public enum CarPlayAction: Equatable, Sendable {
    case open(CarPlayDestination)
    case playTrack(sha1: String)                  // add to the queue
    case playAlbum(artist: String, album: String?)   // clear queue, then queue the album
    case queueAlbum(artist: String, album: String?)  // append the album
    case playRandom, playNewRandom, shuffle
    case playFor(TimeInterval)
    case playUntil(Date)
    case setPlayForever(Bool)
    case requestClearQueue, confirmedClearQueue
    case play, pause
    case none

    // What the playback log calls it; nil for what is not logged. Never print
    // the value itself: it can hold artist and album names.
    var logName: String? {
        switch self {
        case .open, .requestClearQueue, .none: return nil
        case .playTrack(let sha1): return "play-track \(PlaybackLog.trackID(sha1))"
        case .playAlbum: return "play-album"
        case .queueAlbum: return "queue-album"
        case .playRandom: return "play-random"
        case .playNewRandom: return "play-new-random"
        case .shuffle: return "shuffle"
        case .playFor: return "play-for"
        case .playUntil: return "play-until"
        case .setPlayForever(let on): return "play-forever-\(on ? "on" : "off")"
        case .confirmedClearQueue: return "clear-queue"
        case .play: return "play"
        case .pause: return "pause"
        }
    }
}

public struct CarPlayRow: Equatable, Sendable {
    public let title: String
    public let subtitle: String?
    public let action: CarPlayAction
    // album rows: where to look for the cover (key + downloaded files to read)
    public let artworkKey: String?
    public let artworkTrackHashes: [String]

    public init(title: String, subtitle: String?, action: CarPlayAction,
                artworkKey: String? = nil, artworkTrackHashes: [String] = []) {
        self.title = title
        self.subtitle = subtitle
        self.action = action
        self.artworkKey = artworkKey
        self.artworkTrackHashes = artworkTrackHashes
    }
}

public struct CarPlaySection: Equatable, Sendable {
    public let header: String?
    public let rows: [CarPlayRow]
}

public struct CarPlayScreen: Equatable, Sendable {
    public let title: String
    public let sections: [CarPlaySection]
    // shown instead of the list when there is nothing to list
    public let emptyMessage: String?
}

@MainActor
public final class CarPlayContentModel {
    public static let connectingMessage = "Connecting…"
    public static let noDownloadsMessage = "No downloaded tracks"
    public static let emptyQueueMessage = "Queue is empty"

    // nil until the client connects
    public var trackFetcher: TrackFetcher?
    // CPListTemplate.maximumItemCount, across all sections. Read each time a
    // list is built: the car can change it with its limits.
    public var maxItems: Int { max(1, itemLimit()) }
    private let itemLimit: @MainActor () -> Int
    private let playbackLog: PlaybackLog

    public init(trackFetcher: TrackFetcher?,
                maxItems: @autoclosure @escaping @MainActor () -> Int = 100,
                playbackLog: PlaybackLog = .shared) {
        self.trackFetcher = trackFetcher
        self.itemLimit = maxItems
        self.playbackLog = playbackLog
    }

    // MARK: - Screens

    public func screen(for destination: CarPlayDestination, now: Date = Date(), calendar: Calendar = .current) -> CarPlayScreen {
        switch destination {
        case .actions: return actionsScreen()
        case .playFor:
            let rows = [30, 60, 120, 180].map { minutes in
                CarPlayRow(title: minutes == 30 ? "30m" : "\(minutes / 60)h", subtitle: nil,
                           action: .playFor(TimeInterval(minutes * 60)))
            }
            return screen(title: "Play For", rows: rows, emptyMessage: nil)
        case .playUntil:
            let formatter = DateFormatter()
            formatter.timeZone = calendar.timeZone
            formatter.timeStyle = .short
            var rows: [CarPlayRow] = []
            var cursor = now
            for _ in 0..<4 {
                guard let date = calendar.nextDate(after: cursor, matching: DateComponents(minute: 0, second: 0),
                                                   matchingPolicy: .strict) else { break }
                rows.append(CarPlayRow(title: formatter.string(from: date), subtitle: nil, action: .playUntil(date)))
                cursor = date
            }
            return screen(title: "Play Until", rows: rows, emptyMessage: nil)
        case .letters: return lettersScreen()
        case .artists(let letter): return artistsScreen(letter: letter)
        case .albums(let artist): return albumsScreen(artist: artist)
        case .tracks(let artist, let album): return tracksScreen(artist: artist, album: album)
        }
    }

    private func canPickTracks(_ fetcher: TrackFetcher) -> Bool {
        !fetcher.cachedTrackSHA1s.isEmpty || (!fetcher.useLocalContentOnly && fetcher.server.hasServer)
    }

    private func actionsScreen() -> CarPlayScreen {
        guard let fetcher = trackFetcher else { return placeholder("Actions", Self.connectingMessage) }
        var rows: [CarPlayRow] = []
        let canPick = canPickTracks(fetcher)
        if canPick {
            rows.append(CarPlayRow(title: "Play Random", subtitle: nil, action: .playRandom))
            rows.append(CarPlayRow(title: "Play New Random", subtitle: nil, action: .playNewRandom))
        }
        rows.append(CarPlayRow(title: "Shuffle Queue", subtitle: nil, action: .shuffle))
        if canPick {
            rows.append(CarPlayRow(title: "Play For…", subtitle: nil, action: .open(.playFor)))
            rows.append(CarPlayRow(title: "Play Until…", subtitle: nil, action: .open(.playUntil)))
        }
        // shown while on even with nothing to pick, so it can be switched off
        if let isOn = fetcher.playForever, canPick || isOn {
            rows.append(CarPlayRow(title: "Play Forever: \(isOn ? "On" : "Off")", subtitle: nil,
                                   action: .setPlayForever(!isOn)))
        }
        rows.append(CarPlayRow(title: "Clear Queue", subtitle: nil, action: .requestClearQueue))
        return screen(title: "Actions", rows: rows, emptyMessage: nil)
    }

    public func queueScreen() -> CarPlayScreen {
        guard let fetcher = trackFetcher else { return placeholder("Queue", Self.connectingMessage) }
        var tracks: [AudioTrack] = []
        if let current = fetcher.currentTrack { tracks.append(current) }
        tracks.append(contentsOf: fetcher.pendingTracks)
        guard !tracks.isEmpty else { return placeholder("Queue", Self.emptyQueueMessage) }
        let paused = fetcher.isPaused
        let playPause = CarPlayRow(title: paused ? "Play" : "Pause", subtitle: nil,
                                   action: paused ? .play : .pause)
        // why the music stopped, if it did by itself
        let state = fetcher.playbackProblem?.message ?? (paused ? "Paused" : "Now playing")
        // the Play/Pause row counts towards the car's limit
        let rows = [playPause] + tracks.prefix(maxItems - 1).enumerated().map { index, track in
            CarPlayRow(title: track.Title,
                       subtitle: index == 0 && fetcher.currentTrack != nil
                           ? "\(state) · \(track.Artist)" : track.Artist,
                       action: .none)
        }
        return CarPlayScreen(title: "Queue", sections: [CarPlaySection(header: nil, rows: rows)],
                             emptyMessage: nil)
    }

    private func placeholder(_ title: String, _ message: String) -> CarPlayScreen {
        CarPlayScreen(title: title, sections: [], emptyMessage: message)
    }

    // Guard shared by every Library screen.
    private func libraryGuard(_ title: String) -> (TrackFetcher?, CarPlayScreen?) {
        guard let fetcher = trackFetcher else { return (nil, placeholder(title, Self.connectingMessage)) }
        if fetcher.cachedTrackSHA1s.isEmpty { return (nil, placeholder(title, Self.noDownloadsMessage)) }
        return (fetcher, nil)
    }

    private func cachedTracks(_ fetcher: TrackFetcher, artist: String, album: String?) -> [AudioTrack] {
        fetcher.tracks(forArtist: artist, album: album).filter { fetcher.cachedTrackSHA1s.contains($0.SHA1) }
    }

    // Unsorted: one pass over the tracks, not one scan per artist.
    private func downloadedArtists(_ fetcher: TrackFetcher) -> Set<String> {
        let cached = fetcher.cachedTrackSHA1s
        var downloaded = Set<String>()
        for track in fetcher.allTracks where cached.contains(track.SHA1) {
            downloaded.insert(track.Artist)
        }
        return downloaded.intersection(fetcher.artists.map(\.Artist))
    }

    static func letter(for name: String) -> String {
        guard let first = name.trimmingCharacters(in: .whitespaces).first else { return "#" }
        let s = String(first).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).uppercased()
        guard let c = s.first, c.isLetter else { return "#" }
        return String(c)
    }

    private func lettersScreen() -> CarPlayScreen {
        let (maybe, empty) = libraryGuard("Library")
        guard let fetcher = maybe else { return empty! }
        var counts: [String: Int] = [:]
        for artist in downloadedArtists(fetcher) { counts[Self.letter(for: artist), default: 0] += 1 }
        guard !counts.isEmpty else { return placeholder("Library", Self.noDownloadsMessage) }
        let letters = counts.keys.sorted { a, b in
            if a == "#" { return false }
            if b == "#" { return true }
            return a < b
        }
        let rows = letters.prefix(maxItems).map {
            CarPlayRow(title: $0, subtitle: "\(counts[$0]!) artist\(counts[$0]! == 1 ? "" : "s")",
                       action: .open(.artists(letter: $0)))
        }
        return CarPlayScreen(title: "Library", sections: [CarPlaySection(header: nil, rows: rows)],
                             emptyMessage: nil)
    }

    private func artistsScreen(letter: String) -> CarPlayScreen {
        let (maybe, empty) = libraryGuard(letter)
        guard let fetcher = maybe else { return empty! }
        let artists = downloadedArtists(fetcher)
            .filter { Self.letter(for: $0) == letter }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let rows = artists.map { CarPlayRow(title: $0, subtitle: nil, action: .open(.albums(artist: $0))) }
        return screen(title: letter, rows: rows, emptyMessage: Self.noDownloadsMessage)
    }

    private func albumsScreen(artist: String) -> CarPlayScreen {
        let (maybe, empty) = libraryGuard(artist)
        guard let fetcher = maybe else { return empty! }
        let rows: [CarPlayRow] = fetcher.albums(forArtist: artist).compactMap { track in
            let album = track.Album
            let tracks = cachedTracks(fetcher, artist: artist, album: album)
            let count = tracks.count
            guard count > 0 else { return nil }
            return CarPlayRow(title: album ?? "Singles",
                              subtitle: "\(count) track\(count == 1 ? "" : "s")",
                              action: .open(.tracks(artist: artist, album: album)),
                              artworkKey: TrackArtwork.key(artist: artist, album: album),
                              artworkTrackHashes: tracks.map(\.SHA1))
        }
        return screen(title: artist, rows: rows, emptyMessage: Self.noDownloadsMessage)
    }

    private func tracksScreen(artist: String, album: String?) -> CarPlayScreen {
        let title = album ?? "Singles"
        let (maybe, empty) = libraryGuard(title)
        guard let fetcher = maybe else { return empty! }
        let tracks = cachedTracks(fetcher, artist: artist, album: album)
        guard !tracks.isEmpty else { return placeholder(title, Self.noDownloadsMessage) }
        var rows = [
            CarPlayRow(title: "Play album", subtitle: nil, action: .playAlbum(artist: artist, album: album)),
            CarPlayRow(title: "Queue album", subtitle: nil, action: .queueAlbum(artist: artist, album: album)),
        ]
        for track in tracks {
            rows.append(CarPlayRow(title: track.Title, subtitle: track.Artist,
                                   action: .playTrack(sha1: track.SHA1)))
        }
        return screen(title: title, rows: rows, emptyMessage: nil)
    }

    // One section of the rows the car allows.
    private func screen(title: String, rows: [CarPlayRow], emptyMessage: String?) -> CarPlayScreen {
        guard !rows.isEmpty else { return placeholder(title, emptyMessage ?? Self.noDownloadsMessage) }
        let section = CarPlaySection(header: nil, rows: Array(rows.prefix(maxItems)))
        return CarPlayScreen(title: title, sections: [section], emptyMessage: nil)
    }

    // MARK: - Actions

    // The tracks an album action applies to (downloaded ones only).
    func albumTracks(artist: String, album: String?) -> [AudioTrack] {
        guard let fetcher = trackFetcher else { return [] }
        return cachedTracks(fetcher, artist: artist, album: album)
    }

    // Performs a non-navigation action. Returns false if nothing was done.
    @discardableResult
    public func perform(_ action: CarPlayAction, now: Date = Date()) async -> Bool {
        await outcome(of: action, now: now).succeeded
    }

    // Performs the action, and says whether to show Now Playing: when it
    // started music from silence, or replaced what was playing.
    public func outcome(of action: CarPlayAction, now: Date = Date()) async -> CarPlayOutcome {
        let startsMusic: Bool
        switch action {
        case .playTrack, .playAlbum, .queueAlbum, .playRandom, .playNewRandom,
             .playFor, .playUntil, .play:
            startsMusic = true
        case .shuffle, .setPlayForever, .pause, .requestClearQueue, .confirmedClearQueue,
             .open, .none:
            startsMusic = false
        }
        // the player is asked: what is on screen can lag behind it
        let player = trackFetcher?.audioPlayer.player
        let before = try? await player?.listPlayingQueue()
        let succeeded = await run(action, now: now)
        let after = try? await player?.listPlayingQueue()
        var show = false
        if startsMusic && succeeded {
            if case .playAlbum = action {
                show = true
            } else if !isPlaying(before) {
                show = isPlaying(after)
            }
        }
        if let name = action.logName {
            playbackLog.record("carplay action \(name)"
                + " paused=\(PlaybackLog.paused(before))->\(PlaybackLog.paused(after))"
                + " queued=\(PlaybackLog.queued(after))"
                + " \(succeeded ? "ok" : "failed")"
                + (show ? ", opening Now Playing" : ""))
        }
        return CarPlayOutcome(succeeded: succeeded, showNowPlaying: show)
    }

    // playing, or loading what it is about to play
    private func isPlaying(_ queue: PlayingQueue?) -> Bool {
        guard let queue else { return false }
        return !queue.isPaused && !queue.tracks.isEmpty
    }

    private func run(_ action: CarPlayAction, now: Date) async -> Bool {
        guard let fetcher = trackFetcher, let player = fetcher.audioPlayer.player else { return false }
        do {
            switch action {
            case .playTrack(let sha1):
                _ = try await player.playTrack(withHash: sha1)
            case .playAlbum(let artist, let album):
                let tracks = albumTracks(artist: artist, album: album)
                guard !tracks.isEmpty else { return nothingToPlay(fetcher) }
                _ = try await player.clearPlayingQueue()
                _ = try await player.playTracks(tracks)
            case .queueAlbum(let artist, let album):
                let tracks = albumTracks(artist: artist, album: album)
                guard !tracks.isEmpty else { return nothingToPlay(fetcher) }
                _ = try await player.playTracks(tracks)
            case .playRandom:
                guard canPickTracks(fetcher) else { return nothingToPlay(fetcher) }
                return await fetcher.playRandomTrack(fromDownloads: true).value
            case .playNewRandom:
                guard canPickTracks(fetcher) else { return nothingToPlay(fetcher) }
                return await fetcher.playNewRandomTrack(fromDownloads: true).value
            case .shuffle:
                return await fetcher.shuffleQueue().value
            case .playFor(let duration):
                guard canPickTracks(fetcher) else { return nothingToPlay(fetcher) }
                return await fetcher.playUntil(date: now.addingTimeInterval(duration),
                                               fromDownloads: true).value
            case .playUntil(let date):
                guard canPickTracks(fetcher) else { return nothingToPlay(fetcher) }
                guard date > now else {
                    fetcher.report("That time has already passed")
                    return false
                }
                return await fetcher.playUntil(date: date, fromDownloads: true).value
            case .setPlayForever(let enabled):
                return await fetcher.setPlayForever(enabled)
            case .play:
                return await fetcher.perform("Couldn't resume playing") { _ = try await $0.resumePlaying() }
            case .pause:
                // the row may be stale, and pausing a paused local player resumes it
                return await fetcher.perform("Couldn't pause") {
                    if !$0.isPaused { _ = try await $0.pausePlaying() }
                }
            case .confirmedClearQueue:
                return await fetcher.clearPlayingQueue().value
            case .requestClearQueue, .open, .none:
                return false
            }
            return true
        } catch {
            fetcher.report("Couldn't do that", error)
            return false
        }
    }

    private func nothingToPlay(_ fetcher: TrackFetcher) -> Bool {
        fetcher.report("There is nothing to play")
        return false
    }
}

// The CarPlay lists that are kept up to date (pushed screens are built once).
public enum CarPlayList: Hashable, Sendable {
    case queue, upNext, library, actions
}

// Decides when a CarPlay list needs updating, and when to alert that playback
// has stopped on a problem. What the screens read from the track
// fetcher can change several times at once, so changes are coalesced, a list is only
// updated when its screen differs from the one shown, and the library is only
// rebuilt when the catalog or the downloads change.
@MainActor
public final class CarPlayRefresher {
    private let model: CarPlayContentModel
    private let delay: Duration
    private let apply: @MainActor (CarPlayList, CarPlayScreen) -> Void
    private let alert: @MainActor (String) -> Void
    private let playbackLog: PlaybackLog
    // the problem last alerted, until it clears
    private var alerted: PlaybackProblem?
    private var shown: [CarPlayList: CarPlayScreen] = [:]
    // bumped by attach and detach, so an earlier fetcher's changes are ignored
    private var generation = 0
    private var libraryStale = true
    private(set) var libraryBuilds = 0
    // the scheduled refresh, if any
    private(set) var pending: Task<Void, Never>?

    public init(model: CarPlayContentModel, delay: Duration = .milliseconds(500),
                playbackLog: PlaybackLog = .shared,
                alert: @escaping @MainActor (String) -> Void = { _ in },
                apply: @escaping @MainActor (CarPlayList, CarPlayScreen) -> Void) {
        self.model = model
        self.delay = delay
        self.playbackLog = playbackLog
        self.apply = apply
        self.alert = alert
    }

    public func attach(trackFetcher: TrackFetcher?) {
        stopObserving()
        model.trackFetcher = trackFetcher
        libraryStale = true
        alerted = nil
        refresh()
    }

    public func detach() {
        stopObserving()
        model.trackFetcher = nil
        alerted = nil
    }

    // The car allows more or fewer rows now.
    public func limitsChanged() {
        libraryStale = true
        refresh()
    }

    // The list was replaced by an empty one, so its next screen must be applied.
    public func forget(_ list: CarPlayList) {
        shown[list] = nil
    }

    // Each read is observed until it first changes; the refresh that follows
    // reads, and so observes, again.
    public func refresh() {
        let generation = self.generation
        let problem = withObservationTracking {
            show(model.screen(for: .actions), on: .actions)
            let queue = model.queueScreen()
            show(queue, on: .queue)
            show(queue, on: .upNext)
            // the queue screen does not read it while the queue is empty
            return model.trackFetcher?.playbackProblem
        } onChange: { [weak self] in
            // the fetcher is @MainActor, so its changes are made there. This runs
            // before the value changes, so only take note here.
            MainActor.assumeIsolated { self?.changed(since: generation, library: false) }
        }
        if alerted != problem {
            alerted = problem
            if let problem {
                playbackLog.record("carplay showed problem \(problem.logName)")
                alert(problem.message)
            }
        }
        if libraryStale {
            libraryStale = false
            libraryBuilds += 1
            withObservationTracking {
                // a catalog reload always sets the artists
                _ = model.trackFetcher?.artists
                _ = model.trackFetcher?.cachedTrackSHA1s
                show(model.screen(for: .letters), on: .library)
            } onChange: { [weak self] in
                MainActor.assumeIsolated { self?.changed(since: generation, library: true) }
            }
        }
    }

    private func changed(since generation: Int, library: Bool) {
        guard generation == self.generation else { return }
        if library { libraryStale = true }
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        guard pending == nil else { return }
        pending = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            self.refresh()
        }
    }

    private func stopObserving() {
        generation += 1
        pending?.cancel()
        pending = nil
    }

    private func show(_ screen: CarPlayScreen, on list: CarPlayList) {
        guard shown[list] != screen else { return }
        shown[list] = screen
        apply(list, screen)
    }
}

// Which screen to show while the car limits lists. With nothing playing the tabs
// and their Play row stay; Now Playing opens once the phone's queue plays. It
// acts on changes only, so the user's own navigation is left alone.
@MainActor
public final class CarPlayDriving {
    // shows Now Playing; false if it was on screen already
    private let openNowPlaying: @MainActor () -> Bool
    private let returnToTabs: @MainActor () -> Void
    private let playbackLog: PlaybackLog
    private var trackFetcher: TrackFetcher?
    public private(set) var mode: CarPlayMode = .parked
    // Now Playing has had its turn since the lists were limited
    private var shown = false
    // and it was this that opened it
    private var opened = false
    // bumped to ignore changes from an earlier observation
    private var generation = 0
    // the scheduled look at the player, if any
    private(set) var pending: Task<Void, Never>?

    public init(openNowPlaying: @escaping @MainActor () -> Bool,
                returnToTabs: @escaping @MainActor () -> Void,
                playbackLog: PlaybackLog = .shared) {
        self.playbackLog = playbackLog
        self.openNowPlaying = openNowPlaying
        self.returnToTabs = returnToTabs
    }

    public func setListsLimited(_ listsLimited: Bool) {
        guard let next = mode.transition(listsLimited: listsLimited) else { return }
        mode = next
        playbackLog.record("carplay \(next == .driving ? "driving" : "parked")")
        if next == .parked {
            if opened { returnToTabs() }
            shown = false
            opened = false
        }
        observe()
    }

    public func attach(trackFetcher: TrackFetcher?) {
        self.trackFetcher = trackFetcher
        observe()
    }

    public func detach() {
        attach(trackFetcher: nil)
    }

    private func observe() {
        generation += 1
        pending?.cancel()
        pending = nil
        guard mode == .driving, !shown else { return }
        let generation = self.generation
        let playing = withObservationTracking {
            isPlaying
        } onChange: { [weak self] in
            // runs on the main actor, before the value changes
            MainActor.assumeIsolated { self?.changed(since: generation) }
        }
        guard playing else { return }
        shown = true
        opened = openNowPlaying()
        if opened { playbackLog.record("carplay opened Now Playing") }
    }

    private var isPlaying: Bool {
        guard let fetcher = trackFetcher else { return false }
        // until the phone's own queue has been read, what the fetcher holds can
        // still be the server's
        return fetcher.queueType == .local && fetcher.queueSource != nil
            && !fetcher.isPaused && fetcher.currentTrack != nil
    }

    private func changed(since generation: Int) {
        guard generation == self.generation, pending == nil else { return }
        pending = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            self.pending = nil
            self.observe()
        }
    }
}
