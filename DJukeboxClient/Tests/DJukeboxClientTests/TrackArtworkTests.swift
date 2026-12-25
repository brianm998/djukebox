import Foundation
import Testing
@testable import DJukeboxClient

struct TrackArtworkTests {
    // 1x1 PNG
    static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

    static func syncsafe(_ n: Int) -> [UInt8] {
        [UInt8((n >> 21) & 0x7F), UInt8((n >> 14) & 0x7F), UInt8((n >> 7) & 0x7F), UInt8(n & 0x7F)]
    }

    // a minimal MP3: an ID3v2.3 tag (optionally with an APIC frame) + silent MPEG frames
    static func makeMP3(withArt: Bool) throws -> URL {
        var tag = Data()
        if withArt {
            var body = Data([0x00])
            body.append(contentsOf: Array("image/png".utf8) + [0x00, 0x03, 0x00])
            body.append(png)
            var frame = Data(Array("APIC".utf8))
            let size = body.count
            frame.append(contentsOf: [UInt8((size >> 24) & 0xFF), UInt8((size >> 16) & 0xFF),
                                      UInt8((size >> 8) & 0xFF), UInt8(size & 0xFF), 0, 0])
            frame.append(body)
            tag = frame
        }
        var data = Data(Array("ID3".utf8) + [3, 0, 0] + syncsafe(tag.count))
        data.append(tag)
        // MPEG1 Layer III 128kbps 44.1kHz frames (417 bytes each)
        var frame = Data([0xFF, 0xFB, 0x90, 0x00])
        frame.append(Data(count: 413))
        for _ in 0..<40 { data.append(frame) }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".mp3")
        try data.write(to: url)
        return url
    }

    @Test func fileWithEmbeddedArtReturnsImageData() async throws {
        let url = try Self.makeMP3(withArt: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let data = await TrackArtwork.loadEmbeddedArtwork(from: url)
        #expect(data == Self.png)
    }

    @Test func fileWithoutArtIsNilAndNegativelyCached() async throws {
        let url = try Self.makeMP3(withArt: false)
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = TrackArtwork()
        let key = TrackArtwork.key(artist: "A", album: "B")
        #expect(await cache.artwork(forKey: key, fileURLs: [url]) == nil)
        #expect(await cache.artwork(forKey: key, fileURLs: [url]) == nil)
        #expect(await cache.loadCount == 1)
    }

    @Test func artlessFileDoesNotHideTheAlbumsArt() async throws {
        let plain = try Self.makeMP3(withArt: false)
        let art = try Self.makeMP3(withArt: true)
        defer {
            try? FileManager.default.removeItem(at: plain)
            try? FileManager.default.removeItem(at: art)
        }
        let cache = TrackArtwork()
        let key = TrackArtwork.key(artist: "A", album: "B")
        #expect(await cache.artwork(forKey: key, fileURLs: [plain]) == nil)
        #expect(await cache.artwork(forKey: key, fileURLs: [plain, art]) == Self.png)
        #expect(await cache.loadCount == 2)
    }

    @Test func concurrentLoadsOfOneKeyTakeOneCacheSlot() async throws {
        let url = try Self.makeMP3(withArt: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = TrackArtwork(capacity: 1)
        let key = TrackArtwork.key(artist: "A", album: "B")
        async let first = cache.artwork(forKey: key, fileURLs: [url])
        async let second = cache.artwork(forKey: key, fileURLs: [url])
        _ = await (first, second)
        #expect(await cache.cachedArtwork(forKey: key) == Self.png)
    }

    @Test func cacheHitAvoidsReloading() async throws {
        let url = try Self.makeMP3(withArt: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = TrackArtwork()
        let key = TrackArtwork.key(artist: "A", album: "B")
        #expect(await cache.artwork(forKey: key, fileURLs: [url]) == Self.png)
        try FileManager.default.removeItem(at: url)
        #expect(await cache.artwork(forKey: key, fileURLs: [url]) == Self.png)
        #expect(await cache.loadCount == 1)
    }
}
