import Vapor

// In-RAM fast read path over the play history. The database (JukeboxDatabase)
// is the persistent store of record; this mirror is loaded from it at startup
// (`load(plays:skips:)`) and kept in sync write-through. All access is guarded
// by a lock because the dictionaries are read by request handlers on event-loop
// threads while the audio player writes from its own thread.
// @unchecked Sendable: all mutable dictionary state is guarded by `lock`.
public final class History: @unchecked Sendable {

    private var _plays: [String: [Double]] = [:]
    private var _skips: [String: [Double]] = [:]
    // Every play/skip recorded since startup, in the order it was recorded. The
    // /stream push reads it by position, not by event time: an upload from a
    // device that was offline carries an old time but is still new to the others.
    private var _recorded: [(hash: String, time: Double, fullyPlayed: Bool)] = []
    private let lock = NSLock()

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    public var plays: [String: [Double]] { withLock { _plays } }

    /// Monotonic counter that increments whenever a play/skip is recorded.
    public var version: Int { withLock { _recorded.count } }

    /// The plays/skips recorded after `version`, however old their times are,
    /// with the version that includes them.
    func changes(after version: Int) -> (history: PlayingHistory, version: Int) {
        withLock {
            var plays: [String: [Double]] = [:]
            var skips: [String: [Double]] = [:]
            for event in _recorded.dropFirst(version) {
                if event.fullyPlayed {
                    plays[event.hash, default: []].append(event.time)
                } else {
                    skips[event.hash, default: []].append(event.time)
                }
            }
            return (PlayingHistory(plays: plays, skips: skips), _recorded.count)
        }
    }

    var all: PlayingHistory { withLock { PlayingHistory(plays: _plays, skips: _skips) } }

    /// Replace the entire in-RAM history (used to load from the database at startup).
    public func load(plays: [String: [Double]], skips: [String: [Double]]) {
        withLock {
            _plays = plays
            _skips = skips
        }
    }

    public func since(time: Date) -> PlayingHistory {
        withLock {
            var plays: [String: [Double]] = [:]
            var skips: [String: [Double]] = [:]
            for (hash, times) in _plays {
                let newTimes = times.filter { time < Date(timeIntervalSince1970: $0) }
                if newTimes.count > 0 { plays[hash] = newTimes }
            }
            for (hash, times) in _skips {
                let newTimes = times.filter { time < Date(timeIntervalSince1970: $0) }
                if newTimes.count > 0 { skips[hash] = newTimes }
            }
            return PlayingHistory(plays: plays, skips: skips)
        }
    }

    public func hasPlay(for hash: String) -> Bool { withLock { _plays[hash] != nil } }
    public func hasSkip(for hash: String) -> Bool { withLock { _skips[hash] != nil } }

    /// The time of the latest play or skip of every track that has one.
    public func lastHeard() -> [String: Double] {
        withLock {
            var latest: [String: Double] = [:]
            for events in [_plays, _skips] {
                for (hash, times) in events {
                    guard let time = times.max() else { continue }
                    latest[hash] = max(latest[hash] ?? time, time)
                }
            }
            return latest
        }
    }

    public func recordSkip(of hash: String, at time: Double) {
        withLock {
            _skips[hash, default: []].append(time)
            _recorded.append((hash: hash, time: time, fullyPlayed: false))
        }
    }

    public func recordSkip(of hash: String, at time: Date) {
        self.recordSkip(of: hash, at: time.timeIntervalSince1970)
    }

    public func recordPlay(of hash: String, at time: Double) {
        withLock {
            _plays[hash, default: []].append(time)
            _recorded.append((hash: hash, time: time, fullyPlayed: true))
        }
    }

    public func recordPlay(of hash: String, at time: Date) {
        self.recordPlay(of: hash, at: time.timeIntervalSince1970)
    }

    /// Parses the legacy on-disk history format — one `sha1,unixTime,flag` per
    /// line across `history_*.txt` files (flag `1` = play, `0` = skip) — into a
    /// flat list of events. Used for the one-time import into the database.
    /// Throws when the directory or one of those files cannot be read, so an
    /// empty list means the directory was listed and held no events. Hidden
    /// files are ignored: macOS leaves binary `._*.txt` files on some volumes.
    public static func legacyEvents(inDirectory path: String) throws
      -> [(sha1: String, time: Double, fullyPlayed: Bool)]
    {
        var events: [(sha1: String, time: Double, fullyPlayed: Bool)] = []
        let dir = URL(fileURLWithPath: path)
        let urls = try FileManager.default.contentsOfDirectory(
          at: dir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        for url in urls {
            guard url.pathExtension == "txt" else { continue }
            let string = try String(contentsOf: url, encoding: .utf8)
            for line in string.split(whereSeparator: { $0.isNewline }) {
                let data = line.split(separator: ",")
                guard data.count == 3, let time = Double(data[1]) else { continue }
                let sha1 = String(data[0])
                let flag = String(data[2])
                if flag == "1" {
                    events.append((sha1: sha1, time: time, fullyPlayed: true))
                } else if flag == "0" {
                    events.append((sha1: sha1, time: time, fullyPlayed: false))
                }
            }
        }
        return events
    }
}
