import Foundation
import os
import DJukeboxCommon

/// Runs every track download, for the life of the process. A download belongs to
/// no client: it holds only what it needs to fetch and record the file, so a
/// retired client is freed at once, and whichever LocalTracks is alive when the
/// download finishes is told about it.
@MainActor
final class TrackDownloads {
    typealias Fetch = @Sendable (URLRequest) async throws -> (URL, URLResponse)

    struct Request: Sendable {
        let track: AudioTrack
        let source: URLRequest    // where to get it; fixed when it was asked for
        let destination: URL
        let databaseURL: URL?     // for when no LocalTracks is alive to record it
    }

    nonisolated static let shared = TrackDownloads()

    private struct WeakStore: @unchecked Sendable {
        weak var store: LocalTracks?
    }

    private nonisolated let stores = OSAllocatedUnfairLock<[WeakStore]>(initialState: [])
    private nonisolated let fetch: Fetch

    nonisolated init(fetch: @escaping Fetch = { try await URLSession.shared.download(for: $0) }) {
        self.fetch = fetch
    }

    // Tell `store` about downloads that finish from now on.
    nonisolated func register(_ store: LocalTracks) {
        let entry = WeakStore(store: store)
        stores.withLock {
            $0.removeAll { $0.store == nil }
            $0.append(entry)
        }
    }

    // Download one after another, in order.
    nonisolated func enqueue(_ requests: [Request]) -> Task<Void, Never> {
        Task { @MainActor in
            for request in requests {
                Log.d("caching track \(request.track.SHA1)")
                _ = await self.download(request)
            }
            Log.i("cache done")
        }
    }

    // False if the file could not be downloaded.
    func download(_ request: Request) async -> Bool {
        let destURL = request.destination
        if FileManager.default.fileExists(atPath: destURL.path),
           LocalTracks.isLikelyAudioFile(atPath: destURL.path)
        {
            Log.i("\(destURL.path) already exists")
        } else {
            // whatever is there isn't audio (e.g. an old saved error body) —
            // clear it so it can't satisfy the check above again or collide
            // with the moveItem below
            try? FileManager.default.removeItem(atPath: destURL.path)
            do {
                let (localURL, urlResponse) = try await fetch(request.source)
                // download(for:) writes the response body to localURL even for
                // HTTP errors (401/404/5xx), so we MUST check the status — else
                // an error page gets saved as <sha1>.mp3 and recorded as a real
                // downloaded track (junk that can't play).
                let status = (urlResponse as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(status) else {
                    Log.w("download failed for \(request.track.SHA1): HTTP \(status)")
                    return false
                }
                Log.i("moving from \(localURL) to \(destURL)")
                try FileManager.default.moveItem(atPath: localURL.path, toPath: destURL.path)
            } catch {
                Log.w("error: \(error)")
                return false
            }
        }
        record(request)
        return true
    }

    private func record(_ request: Request) {
        let live = stores.withLock { $0 }.compactMap { $0.store }
        if live.isEmpty {
            // the next LocalTracks loads it from the database
            if let databaseURL = request.databaseURL {
                LocalDatabase(path: databaseURL.path)?.upsert(request.track)
            }
        } else {
            for store in live { store.record(request.track) }
        }
    }
}
