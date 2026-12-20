import Foundation

/// A Siri "play <something>" request, reduced to plain strings so the matching
/// is platform neutral and testable (the Intents types stay in the app target).
public struct MediaRequest: Equatable, Sendable {
    public var artist: String?
    public var album: String?
    public var title: String?
    /// The generic media name, when Siri could not tell artist from album or track.
    public var name: String?

    public init(artist: String? = nil, album: String? = nil, title: String? = nil, name: String? = nil) {
        self.artist = artist
        self.album = album
        self.title = title
        self.name = name
    }
}

public enum MediaRequestResult: Equatable, Sendable {
    case matched([AudioTrack])
    case noMatch
    /// More than one artist matched; Siri should say it could not decide.
    case ambiguous
}

/// Maps a spoken request to downloaded tracks only (the caller passes just the
/// downloaded catalog, so nothing that is not on the device can match).
public enum MediaRequestMatcher {

    /// Lowercased, diacritic- and punctuation-insensitive form.
    static func normalize(_ s: String) -> String {
        let folded = s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        let kept = folded.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? Character($0) : " " }
        return String(kept).split(separator: " ").joined(separator: " ")
    }

    private static func matches(_ field: String?, _ query: String) -> Bool {
        guard let field else { return false }
        let f = normalize(field), q = normalize(query)
        guard !q.isEmpty else { return false }
        return f == q || f.contains(q)
    }

    public static func match(_ request: MediaRequest, in downloaded: [AudioTrack]) -> MediaRequestResult {
        func clean(_ s: String?) -> String? {
            guard let s, !normalize(s).isEmpty else { return nil }
            return s
        }
        let artist = clean(request.artist), album = clean(request.album)
        let title = clean(request.title), name = clean(request.name)
        guard artist != nil || album != nil || title != nil || name != nil else { return .noMatch }

        var found: [AudioTrack]
        if artist != nil || album != nil || title != nil {
            found = downloaded.filter { t in
                (artist.map { matches(t.Artist, $0) || matches(t.Credit, $0) } ?? true)
                && (album.map { matches(t.Album, $0) } ?? true)
                && (title.map { matches(t.Title, $0) } ?? true)
            }
        } else {
            let n = name!
            // Prefer the most specific field that matches exactly, then looser.
            let exact: [(AudioTrack) -> String?] = [{ $0.Artist }, { $0.Album }, { $0.Title }]
            found = []
            for field in exact {
                let hits = downloaded.filter { field($0).map { normalize($0) == normalize(n) } ?? false }
                if !hits.isEmpty { found = hits; break }
            }
            if found.isEmpty {
                for field in exact {
                    let hits = downloaded.filter { matches(field($0), n) }
                    if !hits.isEmpty { found = hits; break }
                }
            }
        }
        guard !found.isEmpty else { return .noMatch }

        // A named artist/name resolving to several different artists is ambiguous
        // unless one of them is an exact match.
        let artists = Set(found.map { normalize($0.Artist) })
        if artists.count > 1 {
            if let q = artist ?? (title == nil && album == nil ? name : nil) {
                let exact = found.filter { normalize($0.Artist) == normalize(q) }
                if !exact.isEmpty { found = exact } else { return .ambiguous }
            } else {
                return .ambiguous
            }
        }
        return .matched(found.sorted())
    }
}
