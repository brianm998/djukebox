import SwiftUI
import DJukeboxCommon

// copied from the server
// Sendable: immutable (all stored properties are `let`), so it is safe to pass
// between the URLSession callback threads and the main thread.
public final class PlayingQueue: Decodable, Identifiable, ObservableObject, Sendable {
    public let isPaused: Bool
    public let tracks: [AudioTrack]
    public let playingTrackDuration: TimeInterval?
    public let playingTrackPosition: TimeInterval?

    init(isPaused: Bool,
         tracks: [AudioTrack],
         playingTrackDuration: TimeInterval?,
         playingTrackPosition: TimeInterval?)
    {
        self.isPaused = isPaused
        self.tracks = tracks
        self.playingTrackDuration = playingTrackDuration
        self.playingTrackPosition = playingTrackPosition
    }
}

// copied from the server
// Sendable: immutable (all stored properties are `let`).
public final class PlayingHistory: Decodable, Identifiable, ObservableObject, Sendable {
    let plays: [String: [Double]]
    let skips: [String: [Double]]

    init() {
        self.plays = [:]
        self.skips = [:]
    }
    
    init(plays: [String: [Double]], skips: [String: [Double]]) {
        self.plays = plays
        self.skips = skips
    }

    func recentHistory(startingAt startTime: Date) -> PlayingHistory {
        var recentPlays: [String: [Double]] = [:]
        var recentSkips: [String: [Double]] = [:]
        
        for (hash, times) in self.plays {
            let recentTimes = times.filter { startTime.timeIntervalSince1970 < $0 }
            if recentTimes.count > 0 {
                recentPlays[hash] = recentTimes
            }
        }

        for (hash, times) in self.skips {
            let recentTimes = times.filter { startTime.timeIntervalSince1970 < $0 }
            if recentTimes.count > 0 {
                recentSkips[hash] = recentTimes
            }
        }

        return PlayingHistory(plays: recentPlays, skips: recentSkips)
    }
    
    func merge(with historyToMerge: PlayingHistory) -> PlayingHistory {
        var mergedPlays: [String: [Double]] = [:]
        var mergedSkips: [String: [Double]] = [:]

        for (hash, times) in self.plays {
            if historyToMerge.plays[hash] != nil,
               let timesToMerge = historyToMerge.plays[hash]
            {
                let ff = Set(times)
                mergedPlays[hash] = Array(ff.union(timesToMerge))
            } else {
                mergedPlays[hash] = times
            }
        }

        for (hash, times) in historyToMerge.plays {
            if self.plays[hash] == nil {
                mergedPlays[hash] = times
            }
        }

        for (hash, times) in self.skips {
            if historyToMerge.skips[hash] != nil,
               let timesToMerge = historyToMerge.skips[hash]
            {
                let ff = Set(times)
                mergedSkips[hash] = Array(ff.union(timesToMerge))
            } else {
                mergedSkips[hash] = times
            }
        }

        for (hash, times) in historyToMerge.skips {
            if self.skips[hash] == nil {
                mergedSkips[hash] = times
            }
        }
        
        return PlayingHistory(plays: mergedPlays, skips: mergedSkips)
    }
}

// copied from the server
// Sendable: immutable (all stored properties are `let`), so tracks can move freely
// between the networking callbacks, the audio players, and the main thread.
public final class AudioTrack: Decodable,
                         Identifiable,
                         Comparable,
                         Hashable,
                         Encodable,
                         ObservableObject,
                         AudioTrackType,
                         Sendable
{
    public static func < (lhs: AudioTrack, rhs: AudioTrack) -> Bool {
        if lhs.Artist == rhs.Artist {
            // dig in deeper
            if let lhsAlbum = lhs.Album,
               let rhsAlbum = rhs.Album
            {
                if lhsAlbum == rhsAlbum,
                   let lhsTrackNumberStr = lhs.TrackNumber,
                   let rhsTrackNumberStr = rhs.TrackNumber,
                   let lhsTrackNumber = trackNumber(from: lhsTrackNumberStr),
                   let rhsTrackNumber = trackNumber(from: rhsTrackNumberStr)
                {
                    return lhsTrackNumber < rhsTrackNumber
                } else {
                    return lhsAlbum < rhsAlbum
                }
            } else {
                return lhs.Title < rhs.Title
            }
        } else {
            return lhs.Artist < rhs.Artist
        }
    }
    
    fileprivate static func trackNumber(from stringForm: String) -> Int? {
        // handle "3"
        if let number = Int(stringForm) { return number }

        // handle "3/9"
        let parts = stringForm.components(separatedBy: "/")
        if parts.count == 2, let number = Int(parts[0]) { return number }

        return nil
    }
    
    // Identifiable by content, not by object: a refresh decodes new objects, and
    // lists must see the same rows.
    public var id: String { SHA1 }

    public static func == (lhs: AudioTrack, rhs: AudioTrack) -> Bool {
        return lhs.SHA1 == rhs.SHA1
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(SHA1)
    }

    // == is identity by hash; this compares everything that can be shown
    func hasSameContent(as other: AudioTrack) -> Bool {
        SHA1 == other.SHA1 && Title == other.Title && Artist == other.Artist
            && Album == other.Album && Duration == other.Duration
            && TrackNumber == other.TrackNumber && Filename == other.Filename
            && Credit == other.Credit && Conductor == other.Conductor
            && AudioBitrate == other.AudioBitrate && SampleRate == other.SampleRate
            && Genre == other.Genre && Year == other.Year
            && OriginalDate == other.OriginalDate
    }

    public var timeIntervalString: String {
        // Int(_:) traps on NaN, infinity and out-of-range values
        if let amount = self.timeInterval, amount.isFinite, amount < Double(Int32.max) {
            if amount < 60 {
                return "\(Int(amount))s"
            } else {
                return Swift.Duration.seconds(Int(amount)).formatted(.time(pattern: .minuteSecond))
            }
        } else {
            return ""
        }
    }

    public var timeInterval: Double? {
        // expecting 0:07:11 (approx); anything else is unknown (nil)
        guard let clock = self.Duration?.split(separator: " ").first else { return nil }
        let parts = clock.split(separator: ":")
        let values = parts.compactMap { Double($0) }.filter { $0.isFinite && $0 >= 0 }
        guard parts.count == 3, values.count == 3 else { return nil }
        let total = values[0] * 60 * 60 + values[1] * 60 + values[2]
        return total.isFinite ? total : nil
    }

    public let Credit: String
    public let Artist: String
    public let Album: String?
    public let Conductor: String?
    public let Title: String
    public let Filename: String
    public let SHA1: String
    public let Duration: String?
    public let AudioBitrate: String?
    public let SampleRate: String?
    public let TrackNumber: String?
    public let Genre: String?
    public let Year: String?
    public let OriginalDate: String?

    // Wire-compatible with the server's AudioTrack (and the .json sidecar
    // files): those keys predate the Credit/Artist rename, so they're pinned
    // here rather than renamed.
    private enum CodingKeys: String, CodingKey {
        case Credit = "Artist"
        case Artist = "Band"
        case Album, Conductor, Title, Filename, SHA1, Duration
        case AudioBitrate, SampleRate, TrackNumber, Genre, Year, OriginalDate
    }

    // Memberwise initializer so tracks can be reconstructed from the local
    // SQLite store (a class only gets a synthesized init(from:) for Decodable).
    public init(Credit: String, Artist: String, Album: String?, Conductor: String?,
                Title: String, Filename: String, SHA1: String, Duration: String?,
                AudioBitrate: String?, SampleRate: String?, TrackNumber: String?,
                Genre: String?, Year: String?, OriginalDate: String?)
    {
        self.Credit = Credit
        self.Artist = Artist
        self.Album = Album
        self.Conductor = Conductor
        self.Title = Title
        self.Filename = Filename
        self.SHA1 = SHA1
        self.Duration = Duration
        self.AudioBitrate = AudioBitrate
        self.SampleRate = SampleRate
        self.TrackNumber = TrackNumber
        self.Genre = Genre
        self.Year = Year
        self.OriginalDate = OriginalDate
    }
}

