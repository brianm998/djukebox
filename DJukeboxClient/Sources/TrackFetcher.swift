import Combine
import Foundation
import Observation
import SwiftUI
import DJukeboxCommon

enum TrackFetcherError: Error {
    case noPlayer(PlayingQueueType)
}

public enum PlayingQueueType: String, Decodable, Encodable, Sendable {
    case local
    case remote
}

// How much of a browse-list row is cached locally for offline play: an artist's
// whole catalog, one album, or a single song. Drives the row tint — full = green,
// partial = amber, none = normal text. (Songs are all-or-nothing, so they only ever
// resolve to .full or .none.) See DJTheme.cacheFull / cachePartial / cacheNone.
public enum CacheStatus {
    case none
    case partial
    case full

    public var color: Color {
        switch self {
        case .full:    return DJTheme.cacheFull
        case .partial: return DJTheme.cachePartial
        case .none:    return DJTheme.cacheNone
        }
    }
}

// a track's saved gain (dB), with the track it belongs to
public struct SavedGain: Equatable, Sendable {
    public let sha1: String
    public let decibels: Double
}

// Where the track list load stands, so the UI can say so instead of showing an
// unexplained empty library.
public enum CatalogLoadState: Equatable, Sendable {
    case idle
    case loading
    case failed   // the last attempt failed; online, another is scheduled
    case loaded
}

// What moves while a track plays. Kept apart from TrackFetcher so that a tick
// redraws only the views showing it, not every list observing the fetcher.
@MainActor
@Observable
public final class PlaybackProgress {
    // nil while nothing with a known duration is playing
    public private(set) var bar: ProgressBar.State?
    // time left in the whole queue, and when that will have played
    public private(set) var totalDuration: TimeInterval = 0
    public private(set) var completionTime = Date()

    func setBar(position: TimeInterval?, duration: TimeInterval?) {
        if let duration, duration.isFinite, duration > 0,
           let position, position.isFinite
        {
            guard bar?.level != position || bar?.max != duration else { return }
            bar = ProgressBar.State(level: position, max: duration)
        } else if bar != nil {
            bar = nil
        }
    }

    func setRemaining(_ remaining: TimeInterval) {
        if totalDuration != remaining { totalDuration = remaining }
        // the clock time is shown to the second, so smaller drift isn't a change
        let finish = Date(timeIntervalSinceNow: remaining)
        if abs(finish.timeIntervalSince(completionTime)) >= 0.5 { completionTime = finish }
    }
}

// The catalog by artist and by album, so browsing doesn't scan the whole library.
// Tracks keep their catalog order.
@MainActor
final class CatalogIndex {
    let byArtist: [String: [AudioTrack]]
    let byAlbum: [String: [AudioTrack]]   // keyed by albumStatusKey
    private let tracks: [AudioTrack]

    init(_ tracks: [AudioTrack]) {
        self.tracks = tracks
        byArtist = Dictionary(grouping: tracks) { $0.Artist }
        byAlbum = Dictionary(grouping: tracks) {
            TrackFetcher.albumStatusKey(artist: $0.Artist, album: $0.Album)
        }
    }

    // artist, album and title of each track, lowercased once, on the first search
    private lazy var searchText: [String] = tracks.map {
        "\($0.Artist)\u{1}\($0.Album ?? "")\u{1}\($0.Title)".lowercased()
    }

    // artist names lowercased, each on its first artist search
    private var lowercasedArtists: [String: String] = [:]

    func lowercased(artist: String) -> String {
        if let known = lowercasedArtists[artist] { return known }
        let lowercased = artist.lowercased()
        lowercasedArtists[artist] = lowercased
        return lowercased
    }

    func tracks(containing lowerCaseQuery: String) -> [AudioTrack] {
        zip(tracks, searchText).compactMap { $1.contains(lowerCaseQuery) ? $0 : nil }
    }
}

// A queued song by what it is, not where it is: the queue can advance while an
// edit is on its way.
struct QueueTarget {
    let hash: String
    let occurrence: Int   // which copy of the song, from the front
    let copies: Int       // how many there were

    init(at index: Int, in tracks: [AudioTrack]) {
        let hash = tracks[index].SHA1
        self.hash = hash
        occurrence = tracks[..<index].count { $0.SHA1 == hash }
        copies = tracks.count { $0.SHA1 == hash }
    }

    // Songs leave from the front, so missing copies are the first ones. Nil if
    // this one is gone.
    func index(in tracks: [AudioTrack]) -> Int? {
        let found = tracks.indices.filter { tracks[$0].SHA1 == hash }
        let adjusted = occurrence - max(0, copies - found.count)
        return found.indices.contains(adjusted) ? found[adjusted] : nil
    }
}

// A drag or a delete that the player hasn't answered yet.
struct QueueEdit {
    enum Change {
        case remove
        // the neighbours at the drop point, and its index if both have gone
        case move(before: QueueTarget?, after: QueueTarget?, index: Int)
    }

    let target: QueueTarget
    let change: Change

    static func removal(at index: Int, in tracks: [AudioTrack]) -> QueueEdit {
        QueueEdit(target: QueueTarget(at: index, in: tracks), change: .remove)
    }

    // `destination` is an index in `tracks` with the moved row still there.
    static func move(from: Int, to destination: Int, in tracks: [AudioTrack]) -> QueueEdit {
        var others = tracks
        others.remove(at: from)
        let index = destination > from ? destination - 1 : destination
        return QueueEdit(target: QueueTarget(at: from, in: tracks),
                         change: .move(before: index < others.count ? QueueTarget(at: index, in: others) : nil,
                                       after: index > 0 ? QueueTarget(at: index - 1, in: others) : nil,
                                       index: index))
    }

    // Where the moved row goes, once it has been taken out of `others`.
    private static func insertion(before: QueueTarget?, after: QueueTarget?, index: Int,
                                  in others: [AudioTrack]) -> Int {
        if let next = before?.index(in: others) { return next }
        if let previous = after?.index(in: others) { return previous + 1 }
        return before == nil ? others.count : min(index, others.count)
    }

    // The move to ask of a player whose pending tracks are `tracks`.
    func indexes(in tracks: [AudioTrack]) -> (from: Int, to: Int)? {
        guard let from = target.index(in: tracks) else { return nil }
        guard case let .move(before, after, index) = change else { return (from, from) }
        var others = tracks
        others.remove(at: from)
        return (from, Self.insertion(before: before, after: after, index: index, in: others))
    }

    // `tracks` as they will be. They may already include this edit.
    func applied(to tracks: [AudioTrack]) -> [AudioTrack] {
        // a copy fewer: don't take another one for it
        if case .remove = change, tracks.count(where: { $0.SHA1 == target.hash }) < target.copies {
            return tracks
        }
        guard let (from, to) = indexes(in: tracks) else { return tracks }
        var result = tracks
        let track = result.remove(at: from)
        if case .move = change { result.insert(track, at: to) }
        return result
    }
}

// this is a view model used to update SwiftUI. It is @Observable, so a view is
// redrawn only when a value it read changes; bookkeeping no view reads is
// @ObservationIgnored.
//
// @MainActor: this is a SwiftUI view model. It used to also have to be the
// client's TrackFinderType (a non-isolated DJukeboxCommon protocol the audio
// players call off the main thread), which meant it couldn't be @MainActor and
// every mutation had to be manually routed to the main thread via
// DispatchQueue.main.async. F30 split that non-isolated lookup surface out into
// TrackCatalog (see TrackCatalog.swift); TrackFetcher now delegates its
// TrackFinderType conformance to an owned `catalog` and is free to be a normal
// @MainActor view model. Non-isolated consumers (AVDoghouseAudioPlayer,
// LocalTracks) hold `catalog` directly instead of holding TrackFetcher.
@MainActor
@Observable
public class TrackFetcher {
    // Set on a window's browse fetcher (init(browsing:)), which keeps only its own
    // artist/album/track selection: the catalog, the local cache, the player and
    // the offline flag are all this other fetcher's. Nil on the app's own.
    private let source: TrackFetcher?
    @ObservationIgnored private var sourceSubscriptions: Set<AnyCancellable> = []
    // sent once a (re)loaded catalog is in place
    private let catalogDidUpdate = PassthroughSubject<Void, Never>()
    // sent when downloads have added tracks to an offline catalog
    private let catalogDidGrow = PassthroughSubject<[AudioTrack], Never>()

    // Downloads finished but not yet published; see trackWasCached.
    @ObservationIgnored private var newlyCached: [AudioTrack] = []
    @ObservationIgnored private(set) var cachePublishTask: Task<Void, Never>?
    @ObservationIgnored var cachePublishDelay: Duration = .milliseconds(250)

    // Totals behind artistCacheStatus / albumCacheStatus, so that one download
    // can be counted without going over the catalog again.
    private struct Tally {
        var cached = 0
        var total = 0
        var status: CacheStatus {
            if total == 0 || cached == 0 { return .none }
            return cached >= total ? .full : .partial
        }
    }
    @ObservationIgnored private var artistTallies: [String: Tally] = [:]
    @ObservationIgnored private var albumTallies: [String: Tally] = [:]
    // every catalog entry of each SHA1 that has more than one
    @ObservationIgnored private var duplicateEntries: [String: [AudioTrack]] = [:]

    var allTracks: [AudioTrack] {
        get { source?.allTracks ?? ownAllTracks }
        set { ownAllTracks = newValue }
    }
    private var ownAllTracks: [AudioTrack] = [] {
        didSet {
            ownIndex = nil
            ownCatalogRevision += 1
        }
    }

    private var index: CatalogIndex {
        if let source { return source.index }
        // ownIndex isn't observed (a view's read may build it), so this is
        // what redraws a browse list when the catalog changes
        _ = ownCatalogRevision
        if let ownIndex { return ownIndex }
        let index = CatalogIndex(ownAllTracks)
        ownIndex = index
        return index
    }
    @ObservationIgnored private var ownIndex: CatalogIndex?

    // changes whenever the track list does
    var catalogRevision: Int { source?.catalogRevision ?? ownCatalogRevision }
    private var ownCatalogRevision = 0

    var trackMap: [String:AudioTrack] {
        get { source?.trackMap ?? ownTrackMap }
        set { ownTrackMap = newValue }
    }
    private var ownTrackMap: [String:AudioTrack] = [:]

    // The non-isolated TrackFinderType surface; see TrackCatalog.swift. Kept in
    // sync with trackMap/localTracks below so non-isolated consumers (which hold
    // this directly) always see the current catalog.
    public let catalog: TrackCatalog

    /// The tracks downloaded to this device (what Siri requests may match).
    public var downloadedTracks: [AudioTrack] { localTracks?.downloadedTracks ?? [] }

    var localTracks: LocalTrackType? {
        get { source?.localTracks ?? ownLocalTracks }
        set {
            ownLocalTracks = newValue
            catalog.setLocalTracks(newValue)
        }
    }
    private var ownLocalTracks: LocalTrackType?

    // turn on to not use streaming for tracks (offline mode)
    public var useLocalContentOnly: Bool {
        get { source?.useLocalContentOnly ?? ownUseLocalContentOnly }
        set {
            if let source {
                source.useLocalContentOnly = newValue
                return
            }
            guard newValue != ownUseLocalContentOnly else { return }
            ownUseLocalContentOnly = newValue
            if !newValue {
                localDoghouse?.serverIsBack()
                madeQueueTransfer?.forgetMovedQueue()
            }
            refreshTracks()
            onLocalContentOnlyChange?(newValue)
        }
    }
    private var ownUseLocalContentOnly = false

    // called when useLocalContentOnly actually changes; the owning Client uses
    // it to close the /stream socket while offline and reopen it afterwards
    @ObservationIgnored public var onLocalContentOnlyChange: (@MainActor (Bool) -> Void)?

    // the on-device queue's hashes, or what is shown when the player isn't ours
    private var queuedHashes: [String] {
        if let local = audioPlayer.player as? AsyncAudioPlayer { return local.queuedHashes }
        return (currentTrack.map { [$0.SHA1] } ?? []) + pendingTracks.map { $0.SHA1 }
    }

    var runtimeState: RuntimeState {
        let hashes = queuedHashes
        return RuntimeState(isPaused: self.audioPlayer.player?.isPaused ?? false,
                            isOffline: self.useLocalContentOnly,
                            playingQueue: self.queueType,
                            playingTrack: hashes.first,
                            playingTrackPosition: self.audioPlayer.player?.playingTrackPosition ?? 0,
                            pendingTracks: Array(hashes.dropFirst()))
    }

    @ObservationIgnored fileprivate var initialRuntimeState: RuntimeState?

    // true while a saved local queue is still waiting for the track list
    var isAwaitingSavedState: Bool { initialRuntimeState != nil }

    // Save runtimeState, unless a restore is pending: the player is still empty
    // then, and saving would overwrite the only copy of the saved queue.
    func persistRuntimeState() {
        persistRuntimeState(to: stateFileURL)
    }

    // nil (a fetcher no Client owns) saves nothing. Only the on-device queue
    // is ours to keep: a remote session's queue belongs to the server, and
    // writing it would replace the last offline queue.
    func persistRuntimeState(to url: URL?) {
        guard !isAwaitingSavedState else {
            Log.d("saved state not yet restored; not saving")
            return
        }
        guard queueType == .local else { return }
        lastPersistedShape = currentShape
        lastPersisted = .now
        if let url {
            runtimeState.save(to: url)
        }
    }

    // what changes when the queue or pause state does, but not the position
    private var currentShape: [String] {
        let paused = (audioPlayer.player?.isPaused ?? false) ? "paused" : "playing"
        return [paused] + queuedHashes
    }
    @ObservationIgnored private var lastPersistedShape: [String] = []
    @ObservationIgnored private var lastPersisted: ContinuousClock.Instant?

    // how stale the saved position may get while nothing else changes
    static let positionSaveInterval: Duration = .seconds(10)

    // the periodic save, for the position: everything else is saved as it changes
    func persistRuntimeStateIfDue(now: ContinuousClock.Instant = .now) {
        if let lastPersisted, now - lastPersisted < Self.positionSaveInterval { return }
        persistRuntimeState()
    }

    // save right away when the queue or pause state changed, so a kill just
    // after a track change isn't lost; the periodic save covers the position
    // Off until the owning Client turns it on, so a bare TrackFetcher (previews,
    // tests) never writes the real state file.
    @ObservationIgnored var persistsOnQueueChange = false
    @ObservationIgnored var stateFileURL: URL?

    fileprivate func persistIfQueueChanged() {
        guard persistsOnQueueChange, queueType == .local, currentShape != lastPersistedShape else { return }
        persistRuntimeState()
    }

    // this is called after we get the track list from the server to put the client in the same place as before
    fileprivate func maybeDoInitialSetup() {
        if let initialRuntimeState = self.initialRuntimeState {
            self.initialRuntimeState = nil

            // only restore saved state into the local player; the server manages its own queue
            guard queueType == .local else { return }
            audioPlayer.player?.update(with: playable(initialRuntimeState))
        }
    }

    // Saved hashes can outlive their tracks (removed from the server), so drop
    // the ones the server's catalog no longer knows. Offline, the catalog holds
    // only the downloads and can't tell a removed track from a streamed one, so
    // every hash is kept.
    private func playable(_ state: RuntimeState) -> RuntimeState {
        func keeps(_ hash: String) -> Bool {
            if !canReachServer || catalog.track(forHash: hash) != nil { return true }
            Log.i("saved track \(hash) is gone from the catalog; dropping it")
            return false
        }
        // a saved position belongs to the saved track; don't seek another one to it
        let lostPosition = state.playingTrack.map { catalog.track(forHash: $0) == nil } ?? false
        return RuntimeState(isPaused: state.isPaused,
                            isOffline: state.isOffline,
                            playingQueue: state.playingQueue,
                            playingTrack: state.playingTrack.flatMap { keeps($0) ? $0 : nil },
                            playingTrackPosition: lostPosition ? nil : state.playingTrackPosition,
                            pendingTracks: state.pendingTracks.filter(keeps))
    }
    
    func initialize(with runtimeState: RuntimeState) {
        if runtimeState.playingQueue == .local {
            if trackMap.count == 0 {
                // delay this step until we've got a trackMap
                Log.i("trackMap count \(trackMap.count)")
                self.initialRuntimeState = runtimeState
                Log.i(self.initialRuntimeState)
            } else {
                if let playingTrack = runtimeState.playingTrack {
                    self.currentTrack = self.catalog.audioTrack(forHash: playingTrack) as? AudioTrack
                }
                self.pendingTracks = runtimeState.pendingTracks.compactMap {
                    self.catalog.audioTrack(forHash: $0) as? AudioTrack
                }
            }
        }
        do {
            try self.watch(queue: runtimeState.playingQueue)
        } catch {
            report("Couldn't restore the queue", error)
        }
        // not through the setter: start() does the first load
        ownUseLocalContentOnly = runtimeState.isOffline
    }

    // The first catalog load. Call it after initialize(with:), which says which
    // mode to load in and which queue gets the saved state.
    func start() {
        refreshTracks()
    }
    
    // what is shown on the artists list
    public var artists: [AudioTrack] = []   // one track stands for each artist

    public func artists(matching queryString: String) -> [AudioTrack] {
        guard !queryString.isEmpty else { return artists }
        let lowerCaseQuery = queryString.lowercased()
        let index = self.index
        return artists.filter { index.lowercased(artist: $0.Artist).contains(lowerCaseQuery) }
    }
    
    // what is shown on the albums list
    public var albums: [AudioTrack] = []

    // what is shown on the tracks list
    public var tracks: [AudioTrack] = []

    // Local-cache tint maps for the browse lists (recomputeCacheStatus). Keyed by
    // artist name and by albumStatusKey(artist:album:); cachedTrackSHA1s is the flat
    // set the songs list checks per row. Recomputed whenever the catalog or the set
    // of cached tracks changes. These are derived from the CURRENT catalog, so in
    // offline mode — where the catalog is exactly the cached tracks — every row is
    // fully cached (green).
    // A window's browse fetcher shows its source's.
    public var artistCacheStatus: [String: CacheStatus] {
        get { source?.artistCacheStatus ?? ownArtistCacheStatus }
        set { ownArtistCacheStatus = newValue }
    }
    private var ownArtistCacheStatus: [String: CacheStatus] = [:]
    public var albumCacheStatus: [String: CacheStatus] {
        get { source?.albumCacheStatus ?? ownAlbumCacheStatus }
        set { ownAlbumCacheStatus = newValue }
    }
    private var ownAlbumCacheStatus: [String: CacheStatus] = [:]
    public var cachedTrackSHA1s: Set<String> {
        get { source?.cachedTrackSHA1s ?? ownCachedTrackSHA1s }
        set { ownCachedTrackSHA1s = newValue }
    }
    private var ownCachedTrackSHA1s: Set<String> = []

    // the text at the top of the albums list
    public var albumTitle: String

    // the text at the top of the tracks list
    public var trackTitle: String

    // the last failed user action, for the error banner
    public private(set) var userError: UserError?

    // why the queue being watched has stopped by itself, if it has
    public var playbackProblem: PlaybackProblem?

    // currentTrack is the first item in the playing queue, if any
    public var currentTrack: AudioTrack?

    // pendingTracks contains of the rest of the playing queue from the server
    public var pendingTracks: [AudioTrack] = []

    // this is the direct PlayingQueue json object we get from the server.
    // Not observed: it carries the position, so it changes on every tick.
    public var playingQueue: PlayingQueue? { playingQueueUpdates.value }
    // every queue received, changed or not, without redrawing any view
    // (AudioLevelMonitor wakes on it)
    let playingQueueUpdates = CurrentValueSubject<PlayingQueue?, Never>(nil)

    // whether the queue being watched is paused
    public private(set) var isPaused = false

    // Play Forever on the queue being watched; nil while unknown, or if its
    // server is too old to have it
    public var playForever: Bool? {
        if let source { return source.playForever }
        return ownPlayForever
    }
    private var ownPlayForever: Bool?

    // With Play Forever on and nothing to pause, Play starts a song.
    public var showsPlayButton: Bool {
        isPaused || (playForever == true && currentTrack == nil)
    }

    // position and time remaining; views showing them observe this object
    public let progress: PlaybackProgress

    public var progressBarLevel: ProgressBar.State? { progress.bar }
    public var totalDuration: TimeInterval { progress.totalDuration }
    public var completionTime: Date { progress.completionTime }
    
    let server: ServerType

    public var audioPlayer: ViewObservableAudioPlayer

    public var queueType: PlayingQueueType {
        get { source?.queueType ?? ownQueueType }
        set { ownQueueType = newValue }
    }
    private var ownQueueType: PlayingQueueType = .local {
        didSet {
            if oldValue != ownQueueType {
                queueSource = nil
                awaitingFirstQueue = true
            }
        }
    }

    // The queue list, the progress bar and the playback controls observe this. Wait for
    // the first actual queue, including an empty or unchanged one, before establishing
    // its identity.
    public private(set) var queueSource: UUID?

    func streamConnected() {
        if queueType == .remote {
            queueSource = nil
            awaitingFirstQueue = true
        }
    }

    public private(set) var loadState: CatalogLoadState {
        get { source?.loadState ?? ownLoadState }
        set { ownLoadState = newValue }
    }
    private var ownLoadState: CatalogLoadState = .idle
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    // doubles after each failed load, up to the maximum (tests shorten these)
    @ObservationIgnored var initialRetryDelay: Duration = .seconds(1)
    @ObservationIgnored var maxRetryDelay: Duration = .seconds(60)

    // called after the track list is (re)loaded; HistoryFetcher uses it to
    // resolve entries that arrived before their tracks
    @ObservationIgnored var onCatalogUpdate: (@MainActor () -> Void)?

    @ObservationIgnored var desiredArtist: String?
    @ObservationIgnored var desiredAlbum: String?

    // the artist whose album list is currently shown in the mac/iPad middle column,
    // remembered so it can be re-derived when the catalog changes (e.g. going local)
    @ObservationIgnored var shownAlbumsArtist: String?

    var queues: [PlayingQueueType: AsyncAudioPlayerType] = [:]

#if os(iOS)
    // lock-screen / remote-command integration; owned by Client
    @ObservationIgnored weak var nowPlaying: NowPlayingCoordinator?
    // second observer (owned by AppPlayback, outlives the client); re-attached
    // to each new client's fetcher by the coordinator
    @ObservationIgnored weak var liveActivityObserver: LiveActivityObserver?
#endif

    private func refreshNowPlaying() {
#if os(iOS)
        nowPlaying?.refresh()
        liveActivityObserver?.trackFetcherDidChange(self)
#endif
    }

    public init(withServer server: ServerType) {
        self.source = nil
        self.server = server
        self.catalog = TrackCatalog(serverURL: server.url, authHeaderValue: server.authHeaderValue)
        self.albumTitle = "Albums"
        self.trackTitle = "Songs"
        self.audioPlayer = ViewObservableAudioPlayer()
        self.progress = PlaybackProgress()
    }

    // A fetcher for one window's browse panels, following `source` (see there).
    init(browsing source: TrackFetcher) {
        self.source = source
        self.server = source.server
        self.catalog = source.catalog
        self.albumTitle = "Albums"
        self.trackTitle = "Songs"
        // the same object, so a click always reaches the current queue's player
        self.audioPlayer = source.audioPlayer
        self.progress = source.progress

        source.catalogDidUpdate
            .sink { [weak self] in self?.adoptCatalog() }
            .store(in: &sourceSubscriptions)
        source.catalogDidGrow
            .sink { [weak self] added in
                guard let self, let source = self.source else { return }
                self.artists = source.artists
                self.addToBrowseColumns(added)
            }
            .store(in: &sourceSubscriptions)
        adoptCatalog()
    }

    // the source's catalog changed: redraw this window's selection from it
    private func adoptCatalog() {
        guard let source else { return }
        self.artists = source.artists
        self.reapplyBrowseColumns()
    }

    public func add(queueType: PlayingQueueType, withPlayer player: AsyncAudioPlayerType) {
        queues[queueType] = player
        (player as? ServerAudioPlayer)?.onLiveGainFailure = { [weak self] error in
            self?.report("Couldn't change the volume", error)
        }
    }

    // MARK: - user actions and their failures

    // Tell the user that something they asked for failed.
    public func report(_ what: String, _ error: Error? = nil) {
        // a browse window has no banner of its own
        if let source {
            source.report(what, error)
            return
        }
        let message = error.map { "\(what). \(userDescription(of: $0))" } ?? "\(what)."
        Log.w(message)
        userError = UserError(message: message)
        errorMessages.send(message)
    }

    // each new failure, for a screen that doesn't show the banner (CarPlay)
    public var newErrorMessages: AnyPublisher<String, Never> {
        errorMessages.eraseToAnyPublisher()
    }
    private let errorMessages = PassthroughSubject<String, Never>()

    public func dismissError() {
        userError = nil
    }

    // Run a command on the current player, then read the queue back. A failure
    // is shown to the user, saying `what` failed; false then.
    @discardableResult
    public func perform(_ what: String,
                        _ action: @MainActor (AsyncAudioPlayerType) async throws -> Void) async -> Bool {
        var succeeded = false
        if let player = audioPlayer.player {
            do {
                try await action(player)
                succeeded = true
            } catch {
                report(what, error)
            }
        } else {
            report("\(what): there is no player")
        }
        self.refreshQueue()
        return succeeded
    }

    @discardableResult
    public func setPlayForever(_ enabled: Bool) async -> Bool {
        await perform("Couldn't switch Play Forever \(enabled ? "on" : "off")") {
            try await $0.setPlayForever(enabled)
        }
    }

    // Queue one track; nil (and the user is told) if that failed.
    @discardableResult
    public func playTrack(withHash sha1: String) async -> AudioTrack? {
        var played: AudioTrack?
        await perform("Couldn't play the track") { played = try await $0.playTrack(withHash: sha1) }
        return played
    }

    // Queue all of these; true only once they are queued.
    @discardableResult
    public func playAll(_ tracks: [AudioTrack]) async -> Bool {
        let what = "Couldn't play all tracks"
        var queued = false
        let succeeded = await perform(what) { queued = try await $0.playTracks(tracks) }
        if succeeded && !queued { report("\(what): there are none") }
        return succeeded && queued
    }

    // Switch which queue is driven, from the Play Local toggle.
    public func selectQueue(_ queue: PlayingQueueType) {
        do {
            try watch(queue: queue)
        } catch {
            report("Couldn't switch queues", error)
        }
    }
    
    // Stop on-device playback because the owning client is being replaced. Also
    // drops any not-yet-restored saved state, so a track list that arrives late
    // can't start the old player again. The server's queue is left alone.
    func stopLocalPlayback() {
        initialRuntimeState = nil
        madeQueueTransfer?.retire()
        (queues[.local] as? AsyncAudioPlayer)?.stopLocalPlayback()
    }

    // A queue switch can happen while the replace is in flight. Save the
    // empty local queue even if the remote queue is already on screen.
    func finishMoveToServer() {
        madeQueueTransfer?.forgetMovedQueue()
        (queues[.local] as? AsyncAudioPlayer)?.stopLocalPlayback()
        if queueType == .local {
            persistRuntimeState()
        } else if let stateFileURL {
            RuntimeState(isPaused: true, isOffline: useLocalContentOnly,
                         playingQueue: .local).save(to: stateFileURL)
        }
    }

    // One transfer in either direction for every window.
    public var queueTransfer: QueueTransfer {
        if let source { return source.queueTransfer }
        if let madeQueueTransfer { return madeQueueTransfer }
        let transfer = QueueTransfer(fetcher: self)
        madeQueueTransfer = transfer
        return transfer
    }
    @ObservationIgnored private var madeQueueTransfer: QueueTransfer?

    private var localDoghouse: AVDoghouseAudioPlayer? {
        (queues[.local] as? AsyncAudioPlayer)?.player as? AVDoghouseAudioPlayer
    }

    private func cachedTracksDidChange() {
        localDoghouse?.downloadsChanged()
        madeQueueTransfer?.checkMovedQueue()
    }

    // The server can queue tracks this catalog hasn't listed yet; without
    // them they couldn't be played here.
    func learn(_ tracks: [AudioTrack]) {
        let unknown = tracks.filter { catalog.audioTrack(forHash: $0.SHA1) == nil }
        if !unknown.isEmpty { catalog.insert(unknown) }
    }

    // Download one track through the cache; done at once if it is there. A
    // failure is not reported here: the caller streams the track instead.
    func downloadForHandoff(_ track: AudioTrack) -> Task<Void, Never> {
        guard let localTracks, localFileURL(forHash: track.SHA1) == nil else { return Task {} }
        return localTracks.keepLocal(sha1Hashes: [track.SHA1])
    }

    public func watch(queue: PlayingQueueType) throws {
        if let player = queues[queue] {
            // the on-device queue isn't saved while the server's is shown, so
            // save where it got to. (No player yet means nothing to save.)
            if persistsOnQueueChange, queueType == .local, queue == .remote,
               audioPlayer.player != nil
            {
                persistRuntimeState()
            }
            if queue != queueType {
                // the other queue's setting, and any read of it still to come
                ownPlayForever = nil
                queueReadShown = queueReadsStarted
                queueEdits = []   // still sent, to the queue they were made on
            }
            self.updatePlayingQueue(to: player)
            if self.queueType != queue { self.queueType = queue }
            self.refreshNowPlaying()
            madeQueueTransfer?.checkMovedQueue()
        } else {
            throw TrackFetcherError.noPlayer(queue)
        }
    }
    
    fileprivate func updatePlayingQueue(to player: AsyncAudioPlayerType) {
        self.audioPlayer.player = player
        self.refreshQueue()
    }
    
    static let minimumSearchLength = 2

    // the part of what was typed that is searched for
    static func searchTerm(_ typed: String) -> String {
        typed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func search(for typed: String) -> [AudioTrack] {
        let searchQuery = Self.searchTerm(typed)
        guard searchQuery.count >= Self.minimumSearchLength else { return [] }

        let revision = catalogRevision
        if let lastSearch, lastSearch.query == searchQuery, lastSearch.revision == revision {
            return lastSearch.results
        }
        let results = index.tracks(containing: searchQuery.lowercased())
        lastSearch = (searchQuery, revision, results)
        return results
    }
    @ObservationIgnored private var lastSearch: (query: String, revision: Int, results: [AudioTrack])?
    
    // updates the ui to show the current set of tracks we have
    fileprivate func update(with tracks: [AudioTrack]) {
        localTracks?.adoptMetadata(from: tracks)
        var artistMap: [String:AudioTrack] = [:]
        var sha1Map: [String:AudioTrack] = [:]
        for track in tracks {
            if track.Album == nil {
                Log.d("artist \(track.Artist) has orphaned tracks")
            }
            artistMap[track.Artist] = track
            sha1Map[track.SHA1] = track
        }
        self.allTracks = tracks
        self.artists = Array(artistMap.values).sorted()
        self.trackMap = sha1Map
        self.catalog.update(trackMap: sha1Map)
        self.reapplyBrowseColumns()
        self.recomputeCacheStatus()
        self.maybeDoInitialSetup()
        self.catalogDidUpdate.send()
        self.onCatalogUpdate?()
    }

    // After the catalog is (re)loaded — e.g. switching to local/offline — the mac /
    // iPad 3-column browse view would otherwise keep showing the previous catalog's
    // albums and tracks, since those columns are only refreshed on a tap
    // (showAlbums / showTracks). Re-derive them for the current selection so all
    // three columns reflect the new catalog. (The iPhone navigation views derive
    // their own lists live and don't depend on this.)
    fileprivate func reapplyBrowseColumns() {
        if let artist = self.shownAlbumsArtist {
            self.albums = self.albums(forArtist: artist)
        }
        if let artist = self.desiredArtist {
            self.tracks = self.tracks(forArtist: artist, album: self.desiredAlbum)
        }
    }

    // The task ends with whether it was shuffled.
    @discardableResult
    public func shuffleQueue() -> Task<Bool, Never> {
        Task {
            await self.perform("Couldn't shuffle the queue") { try await $0.shuffleQueue() }
        }
    }
    
    // set while a load the user asked for has yet to succeed or fail
    @ObservationIgnored private var reportLoadFailure = false

    // The Refresh button: unlike other loads, a failure also raises the banner.
    public func refreshTracksForUser() {
        if let source {
            source.refreshTracksForUser()
            return
        }
        reportLoadFailure = true
        refreshTracks()
    }

    public func refreshTracks() {
        if let source {
            source.refreshTracks()
            return
        }
        // whatever was being loaded before is out of date: the mode may have
        // changed, and a late server answer must not replace the offline list
        cancelLoading()
        if useLocalContentOnly {
            if let tracks = localTracks?.downloadedTracks {
                self.update(with: tracks)
            } else {
                self.update(with: [])
                report("There is no local storage on this device")
            }
            self.loadState = localTracks == nil ? .failed : .loaded
            self.reportLoadFailure = false
        } else if server.hasServer {
            self.loadState = .loading
            let server = self.server
            var delay = initialRetryDelay
            let maxDelay = maxRetryDelay
            // weak self, so a discarded fetcher stops retrying
            loadTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        let tracks = try await server.listTracks()
                        // cancelled on the main actor, so this can't be stale
                        guard !Task.isCancelled else { return }
                        self?.update(with: tracks)
                        self?.loadState = .loaded
                        self?.reportLoadFailure = false
                        return
                    } catch {
                        guard !Task.isCancelled, self != nil else { return }
                        Log.w("could not list tracks, retrying in \(delay): \(error)")
                        self?.loadState = .failed
                        if self?.reportLoadFailure == true {
                            self?.reportLoadFailure = false
                            self?.report("Couldn't refresh the tracks", error)
                        }
                    }
                    try? await Task.sleep(for: delay)
                    delay = min(delay * 2, maxDelay)
                }
            }
        } else {
            self.loadState = .idle
        }
    }

    // Drop any track list load in flight, and its retries.
    func cancelLoading() {
        loadTask?.cancel()
        loadTask = nil
    }

    // MARK: - editing the queue

    // `shown` is the list the user was looking at; the queue may have advanced
    // since. The list changes at once, and the command follows.
    @discardableResult
    func movePendingTrack(from offsets: IndexSet, to destination: Int,
                          shown: [AudioTrack]? = nil) -> Task<Void, Never>? {
        let shown = shown ?? pendingTracks
        guard let start = offsets.min(), start >= 0, start < shown.count,
              destination >= 0, destination <= shown.count
        else {
            Log.w("ignoring stale move of \(Array(offsets)) to \(destination) with \(shown.count) pending tracks")
            return nil
        }
        guard destination != start, destination != start + 1 else { return nil }
        // the same move, on the list as it is now
        let intended = QueueEdit.move(from: start, to: destination, in: shown)
        guard let (from, to) = intended.indexes(in: pendingTracks), from != to else { return nil }
        return edit(.move(from: from, to: to > from ? to + 1 : to, in: pendingTracks))
    }

    @discardableResult
    func removePendingTracks(at offsets: IndexSet, shown: [AudioTrack]? = nil) -> Task<Void, Never>? {
        let shown = shown ?? pendingTracks
        // found before any is removed; highest first, so the others stay put
        let indexes = offsets.filter { $0 >= 0 && $0 < shown.count }
            .compactMap { QueueTarget(at: $0, in: shown).index(in: pendingTracks) }
        var last: Task<Void, Never>?
        for index in indexes.sorted(by: >) {
            last = edit(.removal(at: index, in: pendingTracks))
        }
        return last
    }

    private func edit(_ edit: QueueEdit) -> Task<Void, Never>? {
        let what: String
        if case .remove = edit.change {
            what = "Couldn't remove the track"
        } else {
            what = "Couldn't move the track"
        }
        guard let player = audioPlayer.player else {
            report("\(what): there is no player")
            return nil
        }
        if queueEdits.isEmpty { confirmedPending = pendingTracks }
        lastEditID += 1
        let id = lastEditID
        let queue = queueType
        queueEdits.append((id, edit))
        pendingTracks = edit.applied(to: pendingTracks)
        // one at a time, so each is placed in what the ones before it left
        return editChain.add { [weak self] in
            await self?.send(edit, id: id, to: player, of: queue, what: what)
        }
    }

    private func send(_ edit: QueueEdit, id: Int, to player: AsyncAudioPlayerType,
                      of queue: PlayingQueueType, what: String) async {
        var succeeded = false
        var refused = false
        do {
            let pending = Array(try await player.listPlayingQueue().tracks.dropFirst())
            // nothing to send if the song has started, or already is where it goes
            if let (from, to) = edit.indexes(in: pending) {
                let hash = edit.target.hash
                if case .remove = edit.change {
                    refused = try await !player.stopPlayingTrack(withHash: hash, atIndex: from)
                } else if from != to {
                    _ = try await player.movePlayingTrack(withHash: hash, fromIndex: from, toIndex: to)
                }
            }
            succeeded = true
        } catch {
            report(what, error)
        }

        // Read back what the player now has. Reads begun before this are stale.
        queueReadsStarted += 1
        let read = queueReadsStarted
        var answer: PlayingQueue?
        do {
            answer = try await player.listPlayingQueue()
        } catch {
            Log.w("could not list playing queue: \(error)")
        }
        // "false" is also how a track that has already gone is answered
        if refused, let answer,
           answer.tracks.dropFirst().count(where: { $0.SHA1 == edit.target.hash }) >= edit.target.copies
        {
            report(what)
        }
        // nothing left to do if the other queue is shown now
        guard let index = queueEdits.firstIndex(where: { $0.id == id }), queue == queueType else { return }
        queueEdits.remove(at: index)
        if let answer, read > queueReadShown {
            queueReadShown = read
            update(playingQueue: answer)
        } else {
            if succeeded, !refused { confirmedPending = edit.applied(to: confirmedPending) }
            pendingTracks = edited(confirmedPending)
        }
    }

    // the player's pending tracks with the unanswered edits made to them
    private func edited(_ tracks: [AudioTrack]) -> [AudioTrack] {
        queueEdits.reduce(tracks) { $1.edit.applied(to: $0) }
    }

    @ObservationIgnored private var queueEdits: [(id: Int, edit: QueueEdit)] = []
    @ObservationIgnored private var lastEditID = 0
    // what the player last said is pending; kept only while there are edits
    @ObservationIgnored private var confirmedPending: [AudioTrack] = []
    @ObservationIgnored private let editChain = SerialTaskChain()

    // The old song can stay on screen until the new queue arrives. Change
    // identity with that first snapshot, even if it repeats the same song.
    private(set) var queueSession = UUID()
    @ObservationIgnored private var awaitingFirstQueue = false

    func update(playingQueue: PlayingQueue) {
        if awaitingFirstQueue {
            awaitingFirstQueue = false
            queueSession = UUID()
        }
        if queueSource == nil { queueSource = UUID() }
        self.audioPlayer.player?.noteQueue(playingQueue)
        self.playingQueueUpdates.send(playingQueue)
        // only publish what changed: this runs every second, paused or not
        let problem = self.audioPlayer.player?.playbackProblem
        if self.playbackProblem != problem { self.playbackProblem = problem }
        if self.isPaused != playingQueue.isPaused { self.isPaused = playingQueue.isPaused }
        if self.ownPlayForever != playingQueue.playForever { self.ownPlayForever = playingQueue.playForever }

        let current = playingQueue.tracks.first
        if !Self.sameContent(self.currentTrack.map { [$0] } ?? [], current.map { [$0] } ?? []) {
            self.currentTrack = current
        }
        // a queue from before an edit must not undo it on screen
        confirmedPending = Array(playingQueue.tracks.dropFirst())
        let pending = edited(confirmedPending)
        if !Self.sameContent(self.pendingTracks, pending) { self.pendingTracks = pending }
        // keep the volume-button label in sync with whatever is now playing
        let gainSha1 = self.currentTrack?.SHA1
        if gainSha1 != self.lastGainSha1 {
            self.lastGainSha1 = gainSha1
            // the old track's level doesn't apply to this one
            self.currentTrackGainDB = 0
            self.savedGain = nil
            if let gainSha1 {
                self.refreshSavedGain(forHash: gainSha1)
            }
        }
        var totalDuration: TimeInterval = 0
        if let duration = playingQueue.playingTrackDuration, duration.isFinite, duration > 0,
           let position = playingQueue.playingTrackPosition, position.isFinite
        {
            totalDuration = duration - position
        }
        self.progress.setBar(position: playingQueue.playingTrackPosition,
                             duration: playingQueue.playingTrackDuration)
        for (index, track) in playingQueue.tracks.enumerated() {
            if index > 0 { totalDuration += track.timeInterval ?? 0 }
        }
        self.progress.setRemaining(totalDuration)
        self.refreshNowPlaying()
        self.persistIfQueueChanged()
    }
    
    // Read the queue back and show it. Reads overlap (two quick taps, the timer),
    // and a reply to an older one must not replace a newer one already shown.
    // reportingFailure is for the Refresh Queue button; other reads only log.
    public func refreshQueue(reportingFailure: Bool = false) {
        // the queue on screen belongs to the source, not to a browse window
        if let source {
            source.refreshQueue(reportingFailure: reportingFailure)
            return
        }
        queueReadsStarted += 1
        let read = queueReadsStarted
        Task {
            do {
                if let queue = try await audioPlayer.player?.listPlayingQueue(),
                   read > queueReadShown
                {
                    queueReadShown = read
                    self.update(playingQueue: queue)
                }
            } catch {
                if reportingFailure {
                    self.report("Couldn't refresh the queue", error)
                } else {
                    Log.w("could not list playing queue: \(error)")
                }
            }
        }
    }
    @ObservationIgnored private var queueReadsStarted = 0
    @ObservationIgnored private var queueReadShown = 0

    // Track equality is by hash alone; a refresh must also notice new metadata.
    private static func sameContent(_ lhs: [AudioTrack], _ rhs: [AudioTrack]) -> Bool {
        lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { $0.hasSameContent(as: $1) }
    }

    // Advance just the progress bar from a pushed position tick (the server sends
    // these a couple of times a second while playing, between full queue frames),
    // so the bar moves without resending the whole queue. A nil duration/position
    // means "nothing playing" → clear the bar.
    public func updateProgress(position: TimeInterval?, duration: TimeInterval?) {
        self.progress.setBar(position: position, duration: duration)
        self.refreshNowPlaying()
    }

    public func tracks(for audioTrack: AudioTrack) -> [AudioTrack] {
        desiredArtist = audioTrack.Artist
        desiredAlbum = audioTrack.Album

        let key = Self.albumStatusKey(artist: audioTrack.Artist, album: audioTrack.Album)
        return index.byAlbum[key] ?? []
    }

    // show all tracks for the artist/album combo in the passed AudioTrack
    func showTracks(for audioTrack: AudioTrack) {
        let tracks = self.tracks(for: audioTrack)

        self.showAlbums(forArtist: audioTrack.Artist)

        self.tracks = tracks.sorted()
        if let desiredAlbum = self.desiredAlbum {
            self.trackTitle = "\(desiredAlbum)"
        } else if let desiredArtist = self.desiredArtist {
            self.trackTitle = "\(desiredArtist)"
        } else {
            self.trackTitle = "songs"
        }
    }

    public func albums(forArtist artist: String) -> [AudioTrack] {
        var albumMap: [String:AudioTrack] = [:]
        for track in index.byArtist[artist] ?? [] {
            albumMap[track.Album ?? "Singles"] = track
        }
        return Array(albumMap.values).sorted()
    }

    func showAlbums(forArtist artist: String) {
        let albums = self.albums(forArtist: artist)
        Log.d("show albums for \(artist)")
        self.shownAlbumsArtist = artist
        self.albums = albums
        self.albumTitle = "\(artist)"
    }

    public func cacheTracks(forArtist artist: String) {
        self.cache(tracks: self.tracks(forArtist: artist))
    }

    public func tracks(forArtist artist: String) -> [AudioTrack] {
        index.byArtist[artist] ?? []
    }

    // Pure filter (no side effects) for a bound songs panel: an artist's tracks
    // on a specific album (nil album = the artist's singles).
    // the downloaded file for a track, if it is cached locally
    public func localFileURL(forHash sha1: String) -> URL? {
        localTracks?.track(forHash: sha1)?.1
    }

    public func tracks(forArtist artist: String, album: String?) -> [AudioTrack] {
        (index.byAlbum[Self.albumStatusKey(artist: artist, album: album)] ?? []).sorted()
    }

    // The task ends with whether it was cleared.
    @discardableResult
    public func clearPlayingQueue() -> Task<Bool, Never> {
        Task {
            await self.perform("Couldn't clear the queue") { _ = try await $0.clearPlayingQueue() }
        }
    }

    // The task ends with whether a track was queued.
    @discardableResult
    public func playRandomTrack(fromDownloads: Bool = false) -> Task<Bool, Never> {
        Task {
            await self.perform("Couldn't play a random track") {
                let track = try await $0.playRandomTrack(fromDownloads: fromDownloads)
                Log.d("random enqueued: \(track.Title)")
            }
        }
    }

    // The task ends with whether a track was queued.
    @discardableResult
    public func playNewRandomTrack(fromDownloads: Bool = false) -> Task<Bool, Never> {
        Task {
            await self.perform("Couldn't play a new random track") {
                let track = try await $0.playNewRandomTrack(fromDownloads: fromDownloads)
                Log.d("new random enqueued: \(track.Title)")
            }
        }
    }

    // Fill the queue up to `date`. A stopping time was asked for, so Play Forever
    // is switched off first. The players' own playUntil leaves it alone: the
    // lock screen's Play fills an empty queue through that.
    // The task ends with whether both steps worked.
    @discardableResult
    public func playUntil(date: Date, fromDownloads: Bool = false) -> Task<Bool, Never> {
        Task {
            // one player for both, even if the other queue is shown meanwhile
            let player = self.audioPlayer.player
            if date > Date(), self.playForever == true,
               await !self.setPlayForever(false)
            {
                return false
            }
            return await self.perform("Couldn't fill the queue") {
                _ = try await (player ?? $0).playUntil(date: date, fromDownloads: fromDownloads)
            }
        }
    }

    // Persist a playback-gain adjustment (in dB) for a track, scoping it to just
    // that track, its whole album, or its whole artist. The server stores it and
    // applies it the next time a matching track plays. "artist"/"album" key off
    // the Artist field (and Album), matching how the catalog is browsed.
    // True if the server saved it.
    @discardableResult
    public func setVolume(decibels: Double, scope: VolumeScope, for track: AudioTrack) async -> Bool {
        let adjustment: VolumeAdjustment
        switch scope {
        case .track:
            adjustment = VolumeAdjustment(scope: "track", sha1: track.SHA1, decibels: decibels)
        case .album:
            guard let album = track.Album else {
                report("Couldn't save the volume: \(track.Title) has no album")
                return false
            }
            adjustment = VolumeAdjustment(scope: "album", artist: track.Artist,
                                          album: album, decibels: decibels)
        case .artist:
            adjustment = VolumeAdjustment(scope: "artist", artist: track.Artist, decibels: decibels)
        }
        do {
            try await server.setVolumeAdjustment(adjustment)
            Log.d("set \(scope) volume to \(decibels) dB for \(track.Title)")
            // refresh the button label to the new effective gain for this track
            self.refreshSavedGain(forHash: track.SHA1)
            return true
        } catch {
            self.report("Couldn't save the volume", error)
            return false
        }
    }

    // Live-audition a gain on whatever is playing right now (not persisted) so the
    // user hears the change while dragging the slider. Routes through the active
    // player, so it works for both the server (remote) and local playback queues.
    // The master attenuation is folded in so the audition matches what will play.
    public func previewVolume(decibels: Double) {
        audioPlayer.player?.setLivePlaybackGain(decibels: decibels + masterGainDB)
    }

    // MARK: - master volume

    // The single top-level master gain (dB, <= 0 = a reduction from full volume).
    // Observed so the master control reflects it; it composes with the per-track/
    // album/artist gain (previewVolume folds it into every audition, the server
    // folds it into server playback, and Client folds it into local playback).
    public var masterGainDB: Double = 0

    private let masterReductionLimit = 30.0   // reduction-only: -30 dB … 0 dB (full)

    // Put an auditioned track back to `decibels`, unless another track has
    // started since. The player is asked too: currentTrack can lag behind it.
    func restoreVolume(decibels: Double, ifStillPlaying sha1: String) async {
        guard currentTrack?.SHA1 == sha1, let player = audioPlayer.player else { return }
        do {
            let queue = try await player.listPlayingQueue()
            guard queue.tracks.first?.SHA1 == sha1 else { return }
            previewVolume(decibels: decibels)
        } catch {
            report("Couldn't restore the volume", error)
        }
    }

    // Keeps the master level across launches and offline use; set by the owning
    // Client. Nil (previews, tests) means nothing is written.
    var masterGainStore: MasterGainStore? {
        didSet {
            guard let store = masterGainStore, let level = store.level else { return }
            masterGainDB = level
            isMasterGainPending = store.isPending
            queues[.local]?.setMasterGain(decibels: level, reapply: true)
        }
    }

    // a level set here that the server hasn't accepted yet
    @ObservationIgnored private(set) var isMasterGainPending = false
    // bumped by each local change, so an older fetch can't overwrite it
    @ObservationIgnored private var masterGainRevision = 0

    private var canReachServer: Bool { server.hasServer && !useLocalContentOnly }

    @ObservationIgnored private var madeMasterGainSender: LatestValueSender<Double>?

    var masterGainSender: LatestValueSender<Double> {
        if let sender = madeMasterGainSender { return sender }
        let sender = LatestValueSender<Double> { [weak self] db in
            guard let server = self?.server else { return }
            do {
                try await server.setMasterGain(db)
                // still pending if it has moved on since
                if let self, self.masterGainDB == db { self.saveMasterGain(pending: false) }
            } catch {
                self?.report("Couldn't send the master volume to the server", error)
            }
        }
        madeMasterGainSender = sender
        return sender
    }

    private func saveMasterGain(pending: Bool) {
        isMasterGainPending = pending
        masterGainStore?.save(level: masterGainDB, pending: pending)
    }

    // Pull the current master level from the server (it is global, so another
    // client may have changed it), or send it ours if it missed a change.
    // Views call this on appear; Client on startup and on going back online.
    public func refreshMasterGain() {
        // Offline / local-only: there is no server to ask
        guard canReachServer else { return }
        guard !isMasterGainPending else {
            masterGainSender.submit(masterGainDB)
            return
        }
        let revision = masterGainRevision
        Task {
            do {
                let db = try await server.masterGain() ?? 0
                guard revision == masterGainRevision, !isMasterGainPending else { return }
                let changed = db != masterGainDB
                masterGainDB = db
                saveMasterGain(pending: false)
                queues[.local]?.setMasterGain(decibels: db, reapply: changed)
            } catch {
                Log.w("could not refresh master gain: \(error)")
            }
        }
    }

    // Live-audition a new master level on whatever is playing (not yet persisted),
    // re-applying the current track's saved gain with the new master folded in.
    public func previewMasterGain(decibels: Double) {
        masterGainDB = max(-masterReductionLimit, min(0, decibels))
        masterGainRevision += 1
        queues[.local]?.setMasterGain(decibels: masterGainDB, reapply: false)
        previewVolume(decibels: currentTrackGainDB)
    }

    // Persist the current master level (call when the knob settles): on this
    // device now, and on the server now or when it is next reachable.
    public func commitMasterGain() {
        masterGainRevision += 1
        saveMasterGain(pending: true)
        if canReachServer { masterGainSender.submit(masterGainDB) }
    }

    // The currently-playing track's saved gain (dB), observed by the volume
    // control to pre-fill from. refreshCurrentTrackGain() fetches it from the
    // server and updates this on the main thread (views observe it); we avoid
    // threading a caller closure across the async boundary (Swift 6 data-race).
    public var currentTrackGainDB: Double = 0

    // the last saved gain fetched, for the volume sheet
    public private(set) var savedGain: SavedGain?

    // the sha1 currentTrackGainDB was last fetched for, so update(playingQueue:)
    // only re-fetches when the playing track actually changes
    @ObservationIgnored private var lastGainSha1: String?

    public func refreshSavedGain(forHash hash: String) {
        // Offline / local-only: saved gains live on the server, so there is
        // nothing to fetch. This fires on every track change, so skipping it
        // avoids an error log per track (the control keeps its 0 dB default).
        guard server.hasServer else {
            self.currentTrackGainDB = 0
            self.savedGain = nil
            return
        }
        Task {
            do {
                let db = try await server.savedGain(forHash: hash)
                // a late answer for a track that is no longer playing
                guard hash == self.currentTrack?.SHA1 else { return }
                self.currentTrackGainDB = db ?? 0
                self.savedGain = SavedGain(sha1: hash, decibels: db ?? 0)
            } catch {
                Log.w("could not refresh saved gain: \(error)")
            }
        }
    }

    // MARK: - local cache status

    // A stable key for an (artist, album) pair used by albumCacheStatus. A nil album
    // is the artist's "Singles" bucket. Control-character separators keep artist and
    // album names from colliding across the join.
    public static func albumStatusKey(artist: String, album: String?) -> String {
        return "\(artist)\u{1}\(album ?? "\u{2}singles")"
    }

    // The set of locally cached tracks may have changed (a download finished, the
    // cache was cleared, or the reconcile scan pruned a stale row). Recompute the
    // tint maps on the main queue, serialized with the other catalog mutations.
    // Called by LocalTracks.
    public func cacheDidChange() {
        // the whole recompute covers anything still waiting to be published
        newlyCached = []
        self.recomputeCacheStatus()
    }

    // One download finished. Gathers those that finish close together and
    // publishes them once, at a cost that doesn't grow with the catalog.
    func trackWasCached(_ track: AudioTrack) {
        newlyCached.append(track)
        guard cachePublishTask == nil else { return }
        cachePublishTask = Task { [weak self, delay = cachePublishDelay] in
            try? await Task.sleep(for: delay)
            self?.publishNewlyCached()
        }
    }

    private func publishNewlyCached() {
        cachePublishTask = nil
        // one may have been cleared since it finished
        let stored = localTracks?.downloadedTrackMap ?? [:]
        let tracks = newlyCached.filter { stored[$0.SHA1] != nil }
        newlyCached = []
        guard !tracks.isEmpty else { return }

        // offline, the catalog is the downloaded tracks, so it grows too
        var added: [AudioTrack] = []
        if useLocalContentOnly {
            for track in tracks where ownTrackMap[track.SHA1] == nil {
                ownTrackMap[track.SHA1] = track
                ownAllTracks.append(track)
                added.append(track)
                artistTallies[track.Artist, default: Tally()].total += 1
                let albumKey = Self.albumStatusKey(artist: track.Artist, album: track.Album)
                albumTallies[albumKey, default: Tally()].total += 1
            }
        }

        var cached = cachedTrackSHA1s
        var artistStatus = artistCacheStatus
        var albumStatus = albumCacheStatus
        for track in tracks where cached.insert(track.SHA1).inserted {
            // counted as the catalog lists it, which may not be how it was stored
            guard let listed = trackMap[track.SHA1] else { continue }
            for entry in duplicateEntries[track.SHA1] ?? [listed] {
                let albumKey = Self.albumStatusKey(artist: entry.Artist, album: entry.Album)
                artistTallies[entry.Artist]?.cached += 1
                albumTallies[albumKey]?.cached += 1
                artistStatus[entry.Artist] = artistTallies[entry.Artist]?.status
                albumStatus[albumKey] = albumTallies[albumKey]?.status
            }
        }
        artistCacheStatus = artistStatus
        albumCacheStatus = albumStatus
        cachedTrackSHA1s = cached
        // once the catalog has the new tracks too
        defer { cachedTracksDidChange() }

        guard !added.isEmpty else { return }
        catalog.insert(added)
        var newArtists = artists
        var known = Set(newArtists.map { $0.Artist })
        for track in added where known.insert(track.Artist).inserted {
            newArtists.append(track)
        }
        if newArtists.count != artists.count { artists = newArtists.sorted() }
        addToBrowseColumns(added)
        catalogDidGrow.send(added)
        onCatalogUpdate?()
    }

    // Add tracks to whichever album and song lists are on screen.
    private func addToBrowseColumns(_ added: [AudioTrack]) {
        if let artist = shownAlbumsArtist {
            var shown = albums
            for track in added where track.Artist == artist {
                if !shown.contains(where: { $0.Album == track.Album }) { shown.append(track) }
            }
            if shown.count != albums.count { albums = shown.sorted() }
        }
        if let artist = desiredArtist {
            let matching = added.filter { $0.Artist == artist && $0.Album == desiredAlbum }
            if !matching.isEmpty { tracks = (tracks + matching).sorted() }
        }
    }

    // Rebuild artistCacheStatus / albumCacheStatus / cachedTrackSHA1s from the
    // current catalog (allTracks) and the set of locally cached tracks. Main-queue
    // only: allTracks and localTracks.downloadedTrackMap are both mutated there, and
    // the results are observed on the main thread. One O(allTracks) pass; it
    // runs on catalog reload, clear and reconcile. A single download is counted by
    // publishNewlyCached instead.
    fileprivate func recomputeCacheStatus() {
        let cachedSHA1s: Set<String>
        if let map = localTracks?.downloadedTrackMap {
            cachedSHA1s = Set(map.keys)
        } else {
            cachedSHA1s = []
        }

        var artists: [String: Tally] = [:]
        var albums: [String: Tally] = [:]
        var firstSeen: [String: Int] = [:]
        var duplicates: [String: [AudioTrack]] = [:]

        for (index, track) in allTracks.enumerated() {
            let cached = cachedSHA1s.contains(track.SHA1) ? 1 : 0
            artists[track.Artist, default: Tally()].total += 1
            artists[track.Artist, default: Tally()].cached += cached

            let albumKey = Self.albumStatusKey(artist: track.Artist, album: track.Album)
            albums[albumKey, default: Tally()].total += 1
            albums[albumKey, default: Tally()].cached += cached

            if let first = firstSeen[track.SHA1] {
                duplicates[track.SHA1, default: [allTracks[first]]].append(track)
            } else {
                firstSeen[track.SHA1] = index
            }
        }

        self.artistTallies = artists
        self.albumTallies = albums
        self.duplicateEntries = duplicates
        self.artistCacheStatus = artists.mapValues { $0.status }
        self.albumCacheStatus = albums.mapValues { $0.status }
        self.cachedTrackSHA1s = cachedSHA1s
        cachedTracksDidChange()
    }
}

// tell the client which url to use for which track hash. TrackFetcher itself
// doesn't conform to TrackFinderType any more (F30) — that non-isolated surface
// now lives on `catalog` (see TrackCatalog.swift), which non-isolated consumers
// (AVDoghouseAudioPlayer, LocalTracks) hold directly. These conveniences stay on
// TrackFetcher because they touch @MainActor-only state (localTracks,
// currentTrack, pendingTracks).
extension TrackFetcher {
    public func clearCache() {
        localTracks?.clearLocalStore()
    }

    // The queue the app's downloads run on.
    var downloads: TrackDownloads {
        (localTracks as? LocalTracks)?.downloads ?? .shared
    }

    // Asked for again through the current catalog, so a new server address or
    // token is used.
    @discardableResult
    public func retryFailedDownloads() -> Task<Void, Never>? {
        cache(tracks: downloads.failures.map { $0.track })
    }

    // The returned task finishes when the downloads do; it retains neither this
    // fetcher nor the local store. Nil if there is no local store. Tracks that
    // didn't download are reported.
    @discardableResult
    public func cache(tracks: [AudioTrack]) -> Task<Void, Never>? {
        guard let localTracks else {
            report("Couldn't cache: there is no local storage")
            return nil
        }
        let hashes = Set(tracks.map { $0.SHA1 })
        let batch = localTracks.keepLocal(sha1Hashes: tracks.map { $0.SHA1 })
        return Task { [weak self] in
            await batch.value
            // downloads dropped by clearing the cache aren't listed as failures
            let failed = self?.downloads.failures.filter { hashes.contains($0.id) }.count ?? 0
            if failed > 0 {
                self?.report("Couldn't download \(failed) of \(hashes.count) tracks")
            }
        }
    }
    
    public func cacheQueue() {
        cache(tracks: (currentTrack.map { [$0] } ?? []) + pendingTracks)
    }
}
