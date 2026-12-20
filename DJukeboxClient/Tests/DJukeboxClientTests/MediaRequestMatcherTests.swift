import Testing
@testable import DJukeboxClient

struct MediaRequestMatcherTests {
    private func track(_ hash: String, artist: String, album: String?, title: String) -> AudioTrack {
        AudioTrack(Credit: artist, Artist: artist, Album: album, Conductor: nil,
                   Title: title, Filename: "\(hash).mp3", SHA1: hash, Duration: nil,
                   AudioBitrate: nil, SampleRate: nil, TrackNumber: nil,
                   Genre: nil, Year: nil, OriginalDate: nil)
    }

    private var library: [AudioTrack] {
        [track("1", artist: "Beyoncé", album: "Lemonade", title: "Formation"),
         track("2", artist: "Beyoncé", album: "Lemonade", title: "Sorry"),
         track("3", artist: "Miles Davis", album: "Kind of Blue", title: "So What"),
         track("4", artist: "Miles Smith", album: "Other", title: "Thing")]
    }

    private func hashes(_ r: MediaRequestResult) -> Set<String> {
        if case .matched(let t) = r { return Set(t.map(\.SHA1)) }
        return []
    }

    @Test func exactArtist() {
        #expect(hashes(MediaRequestMatcher.match(.init(artist: "Miles Davis"), in: library)) == ["3"])
    }

    @Test func exactAlbum() {
        #expect(hashes(MediaRequestMatcher.match(.init(album: "Lemonade"), in: library)) == ["1", "2"])
    }

    @Test func exactTrack() {
        #expect(hashes(MediaRequestMatcher.match(.init(title: "So What"), in: library)) == ["3"])
    }

    @Test func caseAndDiacriticInsensitive() {
        #expect(hashes(MediaRequestMatcher.match(.init(artist: "BEYONCE"), in: library)) == ["1", "2"])
        #expect(hashes(MediaRequestMatcher.match(.init(name: "kind of blue"), in: library)) == ["3"])
    }

    @Test func nonDownloadedTracksAreExcluded() {
        let downloaded = [track("3", artist: "Miles Davis", album: "Kind of Blue", title: "So What")]
        #expect(MediaRequestMatcher.match(.init(artist: "Beyoncé"), in: downloaded) == .noMatch)
    }

    @Test func noMatch() {
        #expect(MediaRequestMatcher.match(.init(artist: "Nobody"), in: library) == .noMatch)
        #expect(MediaRequestMatcher.match(.init(), in: library) == .noMatch)
    }

    @Test func ambiguousArtists() {
        #expect(MediaRequestMatcher.match(.init(artist: "Miles"), in: library) == .ambiguous)
    }
}
