import Combine
import Foundation
import os
import DJukeboxCommon

/// Runs every track download, for the life of the process, a few at a time. A
/// download belongs to no client: it holds only what it needs to fetch and record
/// the file, so a retired client is freed at once, and whichever LocalTracks is
/// alive when the download finishes is told about it.
@MainActor
final class TrackDownloads: ObservableObject {
    typealias Fetch = @Sendable (URLRequest) async throws -> (URL, URLResponse)

    nonisolated static let maxConcurrent = 3

    // Downloads have their own connection pool, so pause and skip (which use the
    // shared session) never wait behind them.
    nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = maxConcurrent
        configuration.networkServiceType = .background
        return URLSession(configuration: configuration)
    }()

    struct Request: Sendable {
        let track: AudioTrack
        let source: URLRequest    // where to get it; fixed when it was asked for
        let destination: URL
        let databaseURL: URL?     // for when no LocalTracks is alive to record it
    }

    struct Failure: Identifiable, Equatable {
        let track: AudioTrack
        let reason: String
        var id: String { track.SHA1 }
    }

    // How far through the downloads asked for since the last time it was idle.
    struct Progress: Equatable {
        var finished = 0
        var total = 0
        var isActive: Bool { finished < total }
    }

    @Published private(set) var progress = Progress()
    @Published private(set) var failures: [Failure] = []

    nonisolated static let shared = TrackDownloads()

    private typealias Waiter = @MainActor (Bool) -> Void

    private struct Job {
        let request: Request
        var waiters: [Waiter]
        var task: Task<Void, Never>?
    }

    private struct WeakStore: @unchecked Sendable {
        weak var store: LocalTracks?
    }

    private nonisolated let stores = OSAllocatedUnfairLock<[WeakStore]>(initialState: [])
    private nonisolated let fetch: Fetch

    // every download asked for and not yet finished, by destination path
    private var jobs: [String: Job] = [:]
    // those not started, in order; the ones before `nextPending` have been
    private var pending: [String] = []
    private var nextPending = 0
    private var running = 0
    // nothing starts while this is above zero (files are being deleted)
    private var holds = 0

    nonisolated init(fetch: @escaping Fetch = { try await TrackDownloads.session.download(for: $0) }) {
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

    // Download a batch, started in order. The task finishes when all of it has.
    nonisolated func enqueue(_ requests: [Request]) -> Task<Void, Never> {
        Task { @MainActor in
            guard !requests.isEmpty else { return }
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                var left = requests.count
                var stored = 0
                for request in requests {
                    self.add(request) { success in
                        left -= 1
                        if success { stored += 1 }
                        if left == 0 {
                            Log.i("cache done: \(stored) of \(requests.count) tracks stored")
                            done.resume()
                        }
                    }
                }
            }
        }
    }

    // False if the file could not be downloaded.
    func download(_ request: Request) async -> Bool {
        await withCheckedContinuation { continuation in
            add(request) { continuation.resume(returning: $0) }
        }
    }

    func dismissFailures() {
        failures = []
    }

    // Drop everything queued or running. Their waiters are told they failed, but
    // they are not listed as failures.
    func cancelAll() {
        let dropped = jobs
        jobs = [:]
        pending = []
        nextPending = 0
        progress = Progress()
        failures = []
        for job in dropped.values {
            job.task?.cancel()
            for waiter in job.waiters { waiter(false) }
        }
    }

    func hold() {
        holds += 1
    }

    func release() {
        holds -= 1
        startNext()
    }

    private func add(_ request: Request, waiter: @escaping Waiter) {
        let key = request.destination.path
        if jobs[key] != nil {
            jobs[key]?.waiters.append(waiter)
            return
        }
        if failures.contains(where: { $0.id == request.track.SHA1 }) {
            failures.removeAll { $0.id == request.track.SHA1 }
        }
        if jobs.isEmpty { progress = Progress() }
        jobs[key] = Job(request: request, waiters: [waiter])
        pending.append(key)
        progress.total += 1
        startNext()
    }

    private func startNext() {
        while holds == 0, running < Self.maxConcurrent, nextPending < pending.count {
            let key = pending[nextPending]
            nextPending += 1
            guard let request = jobs[key]?.request else { continue }
            running += 1
            jobs[key]?.task = Task { @MainActor in
                let problem = await self.perform(request)
                self.running -= 1
                // a cancelled job is already gone, and its key may be in use again
                if !Task.isCancelled { self.finish(key, problem: problem) }
                self.startNext()
            }
        }
        if nextPending == pending.count {
            pending = []
            nextPending = 0
        }
    }

    private func finish(_ key: String, problem: String?) {
        guard let job = jobs.removeValue(forKey: key) else { return }
        progress.finished += 1
        if let problem {
            Log.w("download failed for \(job.request.track.SHA1): \(problem)")
            failures.append(Failure(track: job.request.track, reason: problem))
        } else {
            record(job.request)
        }
        for waiter in job.waiters { waiter(problem == nil) }
    }

    // Nil once the file is in place, otherwise why it isn't.
    private func perform(_ request: Request) async -> String? {
        let destURL = request.destination
        if FileManager.default.fileExists(atPath: destURL.path),
           LocalTracks.isLikelyAudioFile(atPath: destURL.path)
        {
            Log.i("\(destURL.path) already exists")
            return nil
        }
        // whatever is there isn't audio (e.g. an old saved error body) —
        // clear it so it can't satisfy the check above again or collide
        // with the moveItem below
        try? FileManager.default.removeItem(atPath: destURL.path)
        do {
            Log.d("caching track \(request.track.SHA1)")
            let (localURL, urlResponse) = try await fetch(request.source)
            // cancelled on the main actor, so nothing can land after a clear
            guard !Task.isCancelled else { return "cancelled" }
            // download(for:) writes the response body to localURL even for
            // HTTP errors (401/404/5xx), so we MUST check the status — else
            // an error page gets saved as <sha1>.mp3 and recorded as a real
            // downloaded track (junk that can't play).
            let status = (urlResponse as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else { return "HTTP \(status)" }
            Log.i("moving from \(localURL) to \(destURL)")
            try FileManager.default.moveItem(atPath: localURL.path, toPath: destURL.path)
        } catch {
            return error.localizedDescription
        }
        return nil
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
