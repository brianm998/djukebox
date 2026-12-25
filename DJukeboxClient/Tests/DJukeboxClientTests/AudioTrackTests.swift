import Testing
@testable import DJukeboxClient

struct AudioTrackTests {
    @Test(arguments: ["0:07:11", "0:07:11 (approx)"])
    func parsesDuration(_ duration: String) {
        let track = makeTrack("a", duration: duration)
        #expect(track.timeInterval == 431)
        #expect(track.timeIntervalString == "7:11")
    }

    @Test func formatsShortDurationInSeconds() {
        #expect(makeTrack("a", duration: "0:00:42").timeIntervalString == "42s")
    }

    @Test func missingDurationHasNoInterval() {
        let track = makeTrack("a", duration: nil)
        #expect(track.timeInterval == nil)
        #expect(track.timeIntervalString == "")
    }

    @Test(arguments: ["", " ", "nan:nan:nan", "1:2", "inf:0:0", "0:-1:00",
                      "1e308:0:0", "0:07:xx", "(approx)"])
    func unparseableDurationIsUnknown(_ duration: String) {
        let track = makeTrack("a", duration: duration)
        #expect(track.timeInterval == nil)
        #expect(track.timeIntervalString == "")
    }

    @Test func hugeDurationIsNotFormatted() {
        #expect(makeTrack("a", duration: "1e300:0:0").timeIntervalString == "")
    }

    // album and title orders disagree around a track with no album
    @Test func albumlessTrackDoesNotBreakTheOrder() {
        let tracks = [sortable("a", album: "Z"), sortable("b", album: nil), sortable("c", album: "A")]
        for input in permutations(tracks) {
            #expect(input.sorted().map(\.Title) == ["c", "a", "b"])
        }
    }

    // numbered by value, then unnumbered by title, then SHA1
    @Test func mixedNumberedAlbumSortsTheSameFromAnyOrder() {
        let tracks = [
            sortable("z", number: "2"), sortable("y", number: "10/12"),
            sortable("a", number: nil), sortable("m", number: "x"),
            sortable("m", number: nil, hash: "m2"),
        ]
        for input in permutations(tracks) {
            #expect(input.sorted().map(\.SHA1) == ["z", "y", "a", "m", "m2"])
        }
    }

    private func sortable(_ title: String, album: String? = "Album", number: String? = nil,
                          hash: String? = nil) -> AudioTrack {
        AudioTrack(Credit: "Credit", Artist: "Artist", Album: album, Conductor: nil,
                   Title: title, Filename: "\(title).mp3", SHA1: hash ?? title, Duration: nil,
                   AudioBitrate: nil, SampleRate: nil, TrackNumber: number,
                   Genre: nil, Year: nil, OriginalDate: nil)
    }

    private func permutations(_ tracks: [AudioTrack]) -> [[AudioTrack]] {
        guard tracks.count > 1 else { return [tracks] }
        return tracks.indices.flatMap { index in
            var rest = tracks
            let first = rest.remove(at: index)
            return permutations(rest).map { [first] + $0 }
        }
    }
}
