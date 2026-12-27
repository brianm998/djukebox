import AVFoundation
import CryptoKit
import Foundation

/// Reads a track from the audio file itself, for music with no .json sidecar.
/// Nothing here writes to the file or next to it.
enum AudioFileTags {
    /// What the server can play, as lowercase file extensions.
    static let extensions: Set<String> = ["mp3", "m4a", "aac", "flac", "wav", "aif", "aiff"]

    static func isAudioFile(_ url: URL) -> Bool {
        extensions.contains(url.pathExtension.lowercased())
    }

    /// The file opens, but is not audio this server can play (a protected or
    /// damaged file). Any other error is the disk's.
    struct NotPlayable: Error, CustomStringConvertible {
        let reason: String
        var description: String { "not playable audio: \(reason)" }
    }

    /// The track in the file at `url`, which is `folders` below the music
    /// folder. Blocks while AVFoundation and the hash read the file, so it must
    /// not be called from a Swift concurrency thread.
    static func track(at url: URL, folders: [String]) throws -> AudioTrack {
        let tags: Tags
        do {
            // first, so that a file that is not audio is never hashed
            tags = try blocking { try await readTags(url) }
        } catch {
            // throws the disk's error when the file cannot even be read
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            _ = try handle.read(upToCount: 1)
            throw error as? NotPlayable ?? NotPlayable(reason: error.localizedDescription)
        }
        let names = Names(filename: url.lastPathComponent, folders: folders)
        let unknown = "Unknown Artist"
        return AudioTrack(
          Credit: tags.artist ?? names.artist ?? tags.albumArtist ?? unknown,
          Artist: tags.albumArtist ?? tags.artist ?? names.artist ?? unknown,
          Album: tags.album ?? names.album, Conductor: nil,
          Title: tags.title ?? names.title, Filename: url.lastPathComponent,
          SHA1: try sha1(of: url), Duration: tags.duration,
          AudioBitrate: nil, SampleRate: nil,
          TrackNumber: tags.trackNumber ?? names.trackNumber, Genre: tags.genre,
          Year: tags.year, OriginalDate: nil)
    }

    /// Lowercase hex, as `sha1sum` printed it into the sidecars.
    static func sha1(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = Insecure.SHA1()
        var more = true
        while more {
            try autoreleasepool {
                if let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                    hash.update(data: chunk)
                } else {
                    more = false
                }
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - names

    /// What the file's path says, by the rules of the script that used to write
    /// the sidecars: `Artist=Album=Track=Title.ext` or `Artist=Title.ext`, then
    /// `Artist/Album/Title.ext` folders.
    private struct Names {
        var artist: String?
        var album: String?
        var trackNumber: String?
        var title: String

        init(filename: String, folders: [String]) {
            func spaced(_ name: String) -> String { name.replacingOccurrences(of: "_", with: " ") }
            let stem = spaced((filename as NSString).deletingPathExtension)
            let parts = stem.split(separator: "=", omittingEmptySubsequences: false).map(String.init)
            title = stem
            if parts.count == 4, !parts.contains("") {
                (artist, album, trackNumber, title) = (parts[0], parts[1], parts[2], parts[3])
            } else if parts.count == 2, !parts.contains(""), !parts[0].contains(".") {
                (artist, title) = (parts[0], parts[1])
            } else if folders.count >= 2 {
                artist = spaced(folders[folders.count - 2])
                album = spaced(folders[folders.count - 1])
            }
        }
    }

    // MARK: - tags

    private struct Tags: Sendable {
        var title, artist, albumArtist, album, trackNumber, genre, year, duration: String?
    }

    private static func readTags(_ url: URL) async throws -> Tags {
        let asset = AVURLAsset(url: url)
        let (length, playable, protected) =
          try await asset.load(.duration, .isPlayable, .hasProtectedContent)
        guard !protected else { throw NotPlayable(reason: "protected content") }
        guard playable, try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
            throw NotPlayable(reason: "no playable audio track")
        }

        // by lowercased identifier, such as "id3/tpe2" or "vorb/albumartist"
        var values: [String: String] = [:]
        for format in try await asset.load(.availableMetadataFormats) {
            for item in try await asset.loadMetadata(for: format) {
                guard let identifier = item.identifier?.rawValue.lowercased() else { continue }
                var value = try? await item.load(.stringValue)
                // the iTunes track number is binary
                if identifier == "itsk/trkn", let data = try? await item.load(.dataValue) {
                    value = trackNumber(fromAtom: [UInt8](data))
                }
                guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines
                                                             .union(.controlCharacters)),
                      !text.isEmpty else { continue }
                for key in [identifier, item.commonKey.map { "common/\($0.rawValue.lowercased())" }] {
                    if let key, values[key] == nil { values[key] = text }
                }
            }
        }
        func first(_ keys: String...) -> String? {
            keys.lazy.compactMap { values[$0] }.first
        }

        var tags = Tags()
        tags.title = first("id3/tit2", "itsk/%a9nam", "vorb/title", "caaf/info-title",
                           "common/title")
        tags.artist = first("id3/tpe1", "itsk/%a9art", "vorb/artist", "caaf/info-artist",
                            "common/artist")
        tags.albumArtist = first("id3/tpe2", "itsk/aart", "vorb/albumartist",
                                 "vorb/album%20artist", "vorb/album artist")
        tags.album = first("id3/talb", "itsk/%a9alb", "vorb/album", "caaf/info-album",
                           "common/albumname")
        tags.trackNumber = first("id3/trck", "itsk/trkn", "vorb/tracknumber",
                                 "caaf/info-track%20number")
        tags.genre = first("id3/tcon", "itsk/%a9gen", "vorb/genre", "caaf/info-genre")
        tags.year = first("id3/tdrc", "id3/tyer", "itsk/%a9day", "vorb/date", "vorb/year",
                          "caaf/info-year", "caaf/info-recorded%20date")
          .map { String($0.prefix(4)) }

        let seconds = length.seconds
        if seconds.isFinite, seconds > 0, seconds < Double(Int32.max) {
            let total = Int(seconds.rounded())
            tags.duration = String(format: "%d:%02d:%02d",
                                   total / 3600, total / 60 % 60, total % 60)
        }
        return tags
    }

    /// "3" or "3/10" from a `trkn` atom: two zero bytes, then the number and
    /// the total as 16-bit big-endian.
    private static func trackNumber(fromAtom bytes: [UInt8]) -> String? {
        guard bytes.count >= 6 else { return nil }
        let number = Int(bytes[2]) << 8 | Int(bytes[3])
        let total = Int(bytes[4]) << 8 | Int(bytes[5])
        guard number > 0 else { return nil }
        return total > 0 ? "\(number)/\(total)" : "\(number)"
    }

    // MARK: - async AVFoundation from the synchronous scan

    // @unchecked Sendable: written once before the semaphore is signalled and
    // read only after waiting for it.
    private final class Outcome<Value>: @unchecked Sendable {
        var result: Result<Value, Error>?
    }

    private static func blocking<Value: Sendable>(
      _ work: @escaping @Sendable () async throws -> Value) throws -> Value
    {
        let outcome = Outcome<Value>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do {
                outcome.result = .success(try await work())
            } catch {
                outcome.result = .failure(error)
            }
            done.signal()
        }
        done.wait()
        return try outcome.result!.get()
    }
}
