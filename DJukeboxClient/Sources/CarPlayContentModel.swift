import Foundation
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

public enum CarPlayDestination: Equatable, Sendable {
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
    case none
}

public struct CarPlayRow: Equatable, Sendable {
    public let title: String
    public let subtitle: String?
    public let action: CarPlayAction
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
    // CPListTemplate.maximumItemCount / maximumSectionCount
    public let maxItems: Int
    public let maxSections: Int

    public init(trackFetcher: TrackFetcher?, maxItems: Int = 100, maxSections: Int = 20) {
        self.trackFetcher = trackFetcher
        self.maxItems = max(1, maxItems)
        self.maxSections = max(1, maxSections)
    }

    // MARK: - Screens

    public func screen(for destination: CarPlayDestination) -> CarPlayScreen {
        switch destination {
        case .letters: return lettersScreen()
        case .artists(let letter): return artistsScreen(letter: letter)
        case .albums(let artist): return albumsScreen(artist: artist)
        case .tracks(let artist, let album): return tracksScreen(artist: artist, album: album)
        }
    }

    public func queueScreen() -> CarPlayScreen {
        guard let fetcher = trackFetcher else { return placeholder("Queue", Self.connectingMessage) }
        var tracks: [AudioTrack] = []
        if let current = fetcher.currentTrack { tracks.append(current) }
        tracks.append(contentsOf: fetcher.pendingTracks)
        guard !tracks.isEmpty else { return placeholder("Queue", Self.emptyQueueMessage) }
        let rows = tracks.prefix(maxItems).enumerated().map { index, track in
            CarPlayRow(title: track.Title,
                       subtitle: index == 0 && fetcher.currentTrack != nil
                           ? "Now playing · \(track.Artist)" : track.Artist,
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

    private func downloadedArtists(_ fetcher: TrackFetcher) -> [String] {
        let names = Set(fetcher.artists.map(\.Artist))
        return names.filter { artist in
            fetcher.tracks(forArtist: artist).contains { fetcher.cachedTrackSHA1s.contains($0.SHA1) }
        }.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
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
        let artists = downloadedArtists(fetcher).filter { Self.letter(for: $0) == letter }
        let rows = artists.map { CarPlayRow(title: $0, subtitle: nil, action: .open(.albums(artist: $0))) }
        return screen(title: letter, rows: rows, emptyMessage: Self.noDownloadsMessage)
    }

    private func albumsScreen(artist: String) -> CarPlayScreen {
        let (maybe, empty) = libraryGuard(artist)
        guard let fetcher = maybe else { return empty! }
        let rows: [CarPlayRow] = fetcher.albums(forArtist: artist).compactMap { track in
            let album = track.Album
            let count = cachedTracks(fetcher, artist: artist, album: album).count
            guard count > 0 else { return nil }
            return CarPlayRow(title: album ?? "Singles",
                              subtitle: "\(count) track\(count == 1 ? "" : "s")",
                              action: .open(.tracks(artist: artist, album: album)))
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

    // Split rows into sections of at most maxItems, at most maxSections sections.
    private func screen(title: String, rows: [CarPlayRow], emptyMessage: String?) -> CarPlayScreen {
        guard !rows.isEmpty else { return placeholder(title, emptyMessage ?? Self.noDownloadsMessage) }
        var sections: [CarPlaySection] = []
        var index = 0
        while index < rows.count && sections.count < maxSections {
            let chunk = Array(rows[index..<min(index + maxItems, rows.count)])
            sections.append(CarPlaySection(header: nil, rows: chunk))
            index += chunk.count
        }
        return CarPlayScreen(title: title, sections: sections, emptyMessage: nil)
    }

    // MARK: - Actions

    // The tracks an album action applies to (downloaded ones only).
    func albumTracks(artist: String, album: String?) -> [AudioTrack] {
        guard let fetcher = trackFetcher else { return [] }
        return cachedTracks(fetcher, artist: artist, album: album)
    }

    // Performs a non-navigation action. Returns false if nothing was done.
    @discardableResult
    public func perform(_ action: CarPlayAction) async -> Bool {
        guard let player = trackFetcher?.audioPlayer.player else { return false }
        do {
            switch action {
            case .playTrack(let sha1):
                _ = try await player.playTrack(withHash: sha1)
            case .playAlbum(let artist, let album):
                let tracks = albumTracks(artist: artist, album: album)
                guard !tracks.isEmpty else { return false }
                _ = try await player.clearPlayingQueue()
                _ = try await player.playTracks(tracks)
            case .queueAlbum(let artist, let album):
                let tracks = albumTracks(artist: artist, album: album)
                guard !tracks.isEmpty else { return false }
                _ = try await player.playTracks(tracks)
            case .open, .none:
                return false
            }
            return true
        } catch {
            Log.w("carplay action failed: \(error)")
            return false
        }
    }
}
