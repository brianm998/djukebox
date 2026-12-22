import Vapor
import DJukeboxCommon

// @unchecked Sendable: the catalog dictionary is guarded by `lock`. It is
// populated by reconcile()/ingest()/find() (startup and the /discover endpoint)
// and only read by the request handlers.
public final class TrackFinder: TrackFinderType, @unchecked Sendable {

    private let lock = NSLock()
    private var _tracks: [String: (AudioTrackType, [URL])] = [:]
    // bumped on every write, so anything derived from the catalog knows it is stale
    private var _generation = 0

    /// A snapshot of the whole catalog, copied under the lock. Callers that need
    /// only one track should prefer the `…(forHash:)` accessors, which don't copy.
    public var tracks: [String: (AudioTrackType, [URL])] {
        get { lock.lock(); defer { lock.unlock() }; return _tracks }
        set { lock.lock(); defer { lock.unlock() }; _tracks = newValue; _generation += 1 }
    }

    /// Changes whenever the catalog is written (reconcile, ingest).
    public var generation: Int {
        lock.lock(); defer { lock.unlock() }
        return _generation
    }

    /// The catalog together with the generation it belongs to.
    public func snapshot() -> (tracks: [String: (AudioTrackType, [URL])], generation: Int) {
        lock.lock(); defer { lock.unlock() }
        return (_tracks, _generation)
    }

    public func track(forHash sha1Hash: String) -> (AudioTrackType, URL)? {
        lock.lock(); defer { lock.unlock() }
        if let (track, urls) = _tracks[sha1Hash] {
            return (track, urls[0])
        } else {
            return nil
        }
    }

    public func tracks(forCredit credit: String) -> [String: (AudioTrackType, [URL])] {
        lock.lock(); defer { lock.unlock() }
        var ret: [String: (AudioTrackType, [URL])] = [:]
        for (hash, (track, urls)) in _tracks {
            if track.Credit == credit {
                ret[hash] = (track, urls)
            }
        }
        return ret
    }

    public func audioTrack(forHash sha1Hash: String) -> AudioTrackType? {
        lock.lock(); defer { lock.unlock() }
        if let (audioTrack, _) = _tracks[sha1Hash] {
            return audioTrack
        } else {
            return nil
        }
    }
}

