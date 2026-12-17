import Foundation
import DJukeboxCommon

// without these, optional doubles fuck up both the json encoder and decoder
fileprivate let positiveInfinity = "+Infinity"
fileprivate let negativeInfinity = "-Infinity"
fileprivate let NaN = "NaN"

public class RuntimeState: LocalCache, Encodable, Decodable {
    /*
     State we need to keep:
      - paused / playing state
      - offline mode
      - what playing queue 
      - currently playing song, including playing position
      */

    var isPaused: Bool
    var isOffline: Bool
    var playingQueue: PlayingQueueType
    var playingTrack: String?
    var playingTrackPosition: Double?
    var pendingTracks: [String]

    fileprivate static var encoder: JSONEncoder {
        let ret = JSONEncoder()
        ret.nonConformingFloatEncodingStrategy =
          .convertToString(positiveInfinity: positiveInfinity,
                           negativeInfinity: negativeInfinity,
                           nan: NaN)
        return ret
    }
    
    fileprivate static var decoder: JSONDecoder {
        let ret = JSONDecoder()
        ret.nonConformingFloatDecodingStrategy =
          .convertFromString(
            positiveInfinity: positiveInfinity,
            negativeInfinity: negativeInfinity,
            nan: NaN)
        return ret
    }
    
    public init(isPaused: Bool = false,
                isOffline: Bool = false,
                playingQueue: PlayingQueueType,
                playingTrack: String? = nil,
                playingTrackPosition: Double? = nil,
                pendingTracks: [String] = [])
    {

        self.isPaused = isPaused
        self.isOffline = isOffline
        self.playingQueue = playingQueue
        self.playingTrack = playingTrack
        self.playingTrackPosition = playingTrackPosition
        self.pendingTracks = pendingTracks

        
    }
    
    // True when launch should go straight into offline mode and resume
    // playing: saved as offline, on the local queue, with something to play.
    var resumesOfflineOnLaunch: Bool {
        return isOffline && playingQueue == .local
            && (playingTrack != nil || !pendingTracks.isEmpty)
    }

    // A copy that will start playing (not paused) when restored.
    func resumingPlaying() -> RuntimeState {
        return RuntimeState(isPaused: false,
                            isOffline: isOffline,
                            playingQueue: playingQueue,
                            playingTrack: playingTrack,
                            playingTrackPosition: playingTrackPosition,
                            pendingTracks: pendingTracks)
    }

    private static var url: URL? {
        return LocalCache.urlForLibrary(appending: ["State"])?
          .appendingPathComponent("RuntimeState")
          .appendingPathExtension("json")
    }

    // the on-disk format, kept apart from the file I/O so it can be tested
    func encoded() throws -> Data {
        return try RuntimeState.encoder.encode(self)
    }

    static func decoded(from data: Data) throws -> RuntimeState {
        let ret = try RuntimeState.decoder.decode(RuntimeState.self, from: data)
        // one extra step required to keep swift Double? working
        // (infinities aren't usable positions either)
        if let position = ret.playingTrackPosition, !position.isFinite {
            ret.playingTrackPosition = nil
        }
        return ret
    }

    // the last bytes written per file, so an unchanged snapshot isn't rewritten
    private static let lastWritten = NSLock()
    nonisolated(unsafe) private static var lastWrittenData: [URL: Data] = [:]

    private static func shouldWrite(_ data: Data, to url: URL) -> Bool {
        lastWritten.lock(); defer { lastWritten.unlock() }
        // the file may have been removed (e.g. as undecodable) since
        return lastWrittenData[url] != data || !FileManager.default.fileExists(atPath: url.path)
    }

    private static func recordWrite(_ data: Data, to url: URL) {
        lastWritten.lock(); defer { lastWritten.unlock() }
        lastWrittenData[url] = data
    }

    func save() {
        save(to: RuntimeState.url)
    }

    // `url` is a parameter so tests can use a temporary directory instead of
    // the real ~/Library/State.
    func save(to url: URL?) {
        if let url {
            do {
                let jsonData = try self.encoded()
                Log.d(String(data: jsonData, encoding: .utf8))
                guard RuntimeState.shouldWrite(jsonData, to: url) else { return }
                try jsonData.write(to: url, options: .atomic)
                RuntimeState.recordWrite(jsonData, to: url)
            } catch {
                Log.i(self)
                Log.e("error:", error)
            }
        } else {
            Log.e("RuntimeState url unavailable; state not saved")
        }
    }

    static func saved(defaultPlayingQueue: PlayingQueueType = .local) -> RuntimeState {
        return saved(defaultPlayingQueue: defaultPlayingQueue, from: RuntimeState.url)
    }

    // Loads the state saved at `url`, or the defaults when there is no file or
    // it can't be decoded. A file that can't be decoded is removed.
    static func saved(defaultPlayingQueue: PlayingQueueType, from url: URL?) -> RuntimeState {
        if let url, let data = try? Data(contentsOf: url) {
            do {
                return try RuntimeState.decoded(from: data)
            } catch {
                Log.i("error: \(error)")
                // remove any badly written file here
                try? FileManager.default.removeItem(at: url)
            }
        }

        Log.i("failed to load a saved runtime configuration")
        
        // if we can't load from flash, use the default
        return RuntimeState(playingQueue: defaultPlayingQueue)
    }
}


