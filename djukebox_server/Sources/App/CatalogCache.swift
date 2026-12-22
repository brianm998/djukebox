import Crypto
import Foundation

/// Holds the encoded JSON of the whole catalog, so GET /tracks encodes it once
/// per catalog change rather than once per request.
// @unchecked Sendable: `cached` and `_encodeCount` are guarded by `lock`, which
// is never held while encoding.
public final class CatalogCache: @unchecked Sendable {

    public struct Entry: Sendable {
        let generation: Int
        public let body: Data
        public let etag: String

        /// Whether an If-None-Match header names this body (weak comparison).
        public func matches(ifNoneMatch values: [String]) -> Bool {
            values.flatMap { $0.split(separator: ",") }.contains { value in
                var tag = value.trimmingCharacters(in: .whitespaces)
                if tag.hasPrefix("W/") { tag.removeFirst(2) }
                return tag == "*" || tag == etag
            }
        }
    }

    private let trackFinder: TrackFinder
    private let lock = NSLock()
    private var cached: Entry?
    private var _encodeCount = 0
    // serial, so requests arriving together encode once; and off the event loop
    private let encodeQueue = DispatchQueue(label: "djukebox.catalog-encode", qos: .userInitiated)

    init(trackFinder: TrackFinder) {
        self.trackFinder = trackFinder
    }

    /// How many times the catalog has been encoded.
    var encodeCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _encodeCount
    }

    private func fresh() -> Entry? {
        let generation = trackFinder.generation
        lock.lock(); defer { lock.unlock() }
        return cached?.generation == generation ? cached : nil
    }

    /// The encoding of the catalog as it is now.
    public func current() async throws -> Entry {
        if let entry = fresh() { return entry }
        return try await withCheckedThrowingContinuation { continuation in
            encodeQueue.async {
                continuation.resume(with: Result { try self.fresh() ?? self.encode() })
            }
        }
    }

    private func encode() throws -> Entry {
        let (tracks, generation) = trackFinder.snapshot()
        // sorted, so an unchanged catalog keeps its ETag across rescans and restarts
        let list = tracks.sorted { $0.key < $1.key }.compactMap { $0.value.0 as? AudioTrack }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let body = try encoder.encode(list)
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let entry = Entry(generation: generation, body: body, etag: "\"\(digest)\"")

        lock.lock(); defer { lock.unlock() }
        cached = entry
        _encodeCount += 1
        return entry
    }
}
