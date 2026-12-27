import Foundation
import DJukeboxCommon

// A small record of what playback did, kept in release builds too so that a
// stop on the phone or in CarPlay can be explained afterwards. It is separate
// from `Log` and the user can share the file, so callers must never put tokens,
// URLs, server addresses or device names in an event: tracks go through
// trackID() and errors through describe().
//
// @unchecked Sendable: the file and `isEnabled` are only touched on `queue`.
public final class PlaybackLog: @unchecked Sendable {

    // Records nothing until enable(), so only an app that asks for it writes one.
    public static let shared = PlaybackLog(
        fileURL: (FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("playback.log"),
        isEnabled: false)

    public let fileURL: URL
    private let maxBytes: Int
    private var isEnabled: Bool
    private let queue = DispatchQueue(label: "playbackLog", qos: .utility)

    init(fileURL: URL, maxBytes: Int = 1_000_000, isEnabled: Bool = true) {
        self.fileURL = fileURL
        self.maxBytes = maxBytes
        self.isEnabled = isEnabled
    }

    public func enable() {
        queue.async { self.isEnabled = true }
    }

    // Stamped now, written later off the caller's thread, in call order.
    public func record(_ event: String) {
        let date = Date()
        queue.async {
            guard self.isEnabled else { return }
            let stamp = date.ISO8601Format(.init(includingFractionalSeconds: true,
                                                 timeZone: .current))
            self.append(Data("\(stamp) \(event)\n".utf8))
        }
    }

    // Everything recorded so far; waits for pending writes.
    func contents() -> String {
        queue.sync {
            (try? Data(contentsOf: fileURL)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }
    }

    static func trackID(_ hash: String) -> String { String(hash.prefix(8)) }

    // A queue as CarPlay's events give it: "unknown" if it couldn't be read.
    static func paused(_ queue: PlayingQueue?) -> String {
        queue.map { $0.isPaused ? "yes" : "no" } ?? "unknown"
    }

    static func queued(_ queue: PlayingQueue?) -> String {
        queue.map { String($0.tracks.count) } ?? "unknown"
    }

    // Domains and codes only, down the chain of underlying errors: descriptions
    // and userInfo can carry the stream URL, and with it the server's address.
    static func describe(_ error: Error?) -> String {
        var next = error as NSError?
        var parts: [String] = []
        while let error = next, parts.count < 4 {
            parts.append("\(error.domain) \(error.code)")
            next = error.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return parts.isEmpty ? "no error given" : parts.joined(separator: " / ")
    }

    // Best effort: there is nowhere to report a failed write.
    private func append(_ line: Data) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        if let size = attributes?[.size] as? Int, size + line.count > maxBytes {
            dropOldestHalf()
        }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
        } else {
            try? line.write(to: fileURL)
        }
    }

    private func dropOldestHalf() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        var kept = data.suffix(maxBytes / 2)
        // start on a whole line
        if let newline = kept.firstIndex(of: UInt8(ascii: "\n")) {
            kept = kept[kept.index(after: newline)...]
        }
        try? Data(kept).write(to: fileURL, options: .atomic)
    }
}
