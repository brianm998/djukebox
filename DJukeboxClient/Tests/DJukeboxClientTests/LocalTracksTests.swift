import Foundation
import Testing
@testable import DJukeboxClient

struct LocalTracksTests {
    private func makeStore() -> LocalTracks {
        LocalTracks(trackFinder: TrackCatalog(serverURL: "", authHeaderValue: "local"),
                    databaseURL: nil,
                    scanDisk: false)
    }

    private func track(_ hash: String, title: String) -> AudioTrack {
        AudioTrack(Credit: "Credit", Artist: "Artist", Album: "Album", Conductor: nil,
                   Title: title, Filename: "\(hash).mp3", SHA1: hash, Duration: nil,
                   AudioBitrate: nil, SampleRate: nil, TrackNumber: nil,
                   Genre: nil, Year: nil, OriginalDate: nil)
    }

    @Test func insertingKeepsTheCatalogConsistentAndDeduped() {
        let store = makeStore()
        var latestTitle: [String: String] = [:]

        // 500 inserts over 200 distinct hashes, each with its own title
        for i in 0..<500 {
            let hash = "sha\(i % 200)"
            store.insertDownloaded(track(hash, title: "title\(i)"))
            latestTitle[hash] = "title\(i)"
        }

        let tracks = store.downloadedTracks
        let map = store.downloadedTrackMap
        #expect(tracks.count == 200)
        #expect(map.count == 200)
        #expect(Set(tracks.map { $0.SHA1 }) == Set(latestTitle.keys))
        #expect(Set(map.keys) == Set(latestTitle.keys))
        #expect(tracks.allSatisfy { $0.Title == latestTitle[$0.SHA1] })
        #expect(map.allSatisfy { $0.value.SHA1 == $0.key && $0.value.Title == latestTitle[$0.key] })
        #expect(store.audioTrack(forHash: "sha0")?.Title == latestTitle["sha0"])
    }

    // the first bytes of a file: each "\u{..}" below is a single byte
    private func bytes(_ text: String) -> [UInt8] {
        text.unicodeScalars.map { UInt8($0.value) }
    }

    @Test func sniffAcceptsTheFormatsTheServerServes() {
        let heads = [
            "ID3\u{04}\u{00}\u{00}\u{00}\u{00}\u{00}\u{00}\u{00}\u{00}",
            "\u{FF}\u{FB}\u{90}\u{64}",                  // MPEG frame sync
            "\u{FF}\u{F1}\u{50}\u{80}",                  // ADTS AAC
            "\u{00}\u{00}\u{00}\u{20}ftypM4A ",
            "\u{00}\u{00}\u{00}\u{18}ftypisom",
            "fLaC\u{00}\u{00}\u{00}\u{22}",
            "OggS\u{00}\u{02}",
            "RIFF\u{24}\u{08}\u{00}\u{00}WAVE",
            "FORM\u{00}\u{00}\u{08}\u{00}AIFF",
            "FORM\u{00}\u{00}\u{08}\u{00}AIFC",
        ]
        for head in heads {
            #expect(LocalTracks.looksLikeAudio(bytes(head)), "\(bytes(head))")
        }
    }

    @Test func sniffRejectsErrorBodiesAndShortFiles() {
        let heads = [
            "",
            "ftyp",
            "\u{00}\u{00}\u{00}\u{20}fty",
            "ID",
            "\u{FF}\u{FB}",
            "{\"error\":true,",
            "<!DOCTYPE html>",
            "<html><body>",
            String(repeating: "\u{00}", count: 12),
            "RIFF\u{24}\u{08}\u{00}\u{00}AVI ",
            "FORM\u{00}\u{00}\u{08}\u{00}ILBM",
            "\u{FF}\u{00}\u{00}\u{00}",
        ]
        for head in heads {
            #expect(!LocalTracks.looksLikeAudio(bytes(head)), "\(bytes(head))")
        }
    }
}
