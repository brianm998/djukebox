import Foundation

/// Why a folder cannot be the music folder.
public enum FolderProblem: Equatable, Sendable, CaseIterable {
    case missing, notAFolder, unreadable, empty

    public var message: String {
        switch self {
        case .missing:
            "This folder does not exist. If it is on an external disk, connect the disk and choose it again."
        case .notAFolder:
            "This is a file, not a folder. Choose the folder that holds your music."
        case .unreadable:
            "This folder cannot be read. Choose another one, or give yourself permission to open it."
        case .empty:
            "This folder is empty. Choose the folder that holds your music."
        }
    }
}

public enum FolderStatus: Equatable, Sendable {
    case notChosen
    case checking
    case counting(Int)
    case counted(Int)
    case unusable(FolderProblem)

    public var isUsable: Bool {
        switch self {
        case .counting, .counted: true
        case .notChosen, .checking, .unusable: false
        }
    }

    public var message: String {
        switch self {
        case .notChosen: ""
        case .checking: "Looking at the folder…"
        case .counting(let count): "Counting songs… \(count) so far"
        case .counted(0):
            "Warning: no songs were found in this folder. The server will start with nothing to play."
        case .counted(1): "Found 1 song."
        case .counted(let count): "Found \(count) songs."
        case .unusable(let problem): problem.message
        }
    }
}

public enum MusicFolder {
    /// What the server plays; the same list as AudioFileTags.extensions in
    /// djukebox_server.
    static let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "flac", "wav", "aif", "aiff"]

    static func problem(at path: String) -> FolderProblem? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else {
            return .missing
        }
        guard isDirectory.boolValue else { return .notAFolder }
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: path) else {
            return .unreadable
        }
        // a folder holding only .DS_Store looks empty to its owner
        return entries.allSatisfy { $0.hasPrefix(".") } ? .empty : nil
    }

    /// The songs below `path`, skipping hidden files and what cannot be read.
    /// `progress` hears the count as it grows.
    static func countSongs(at path: String,
                           isCancelled: () -> Bool = { false },
                           progress: (Int) -> Void = { _ in }) -> Int
    {
        // a link to the folder is followed, as the server does
        let root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        guard let files = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles], errorHandler: { _, _ in true })
        else { return 0 }
        var count = 0
        for case let url as URL in files {
            if isCancelled() { break }
            if audioExtensions.contains(url.pathExtension.lowercased()) {
                count += 1
                if count % 100 == 0 { progress(count) }
            }
        }
        return count
    }

    /// Checks and counts off the calling thread, ending with `.counted` or
    /// `.unusable`. Stops when the consumer's task is cancelled.
    public static func scan(_ path: String) -> AsyncStream<FolderStatus> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let cancelled = Flag()
            continuation.onTermination = { _ in cancelled.set() }
            DispatchQueue.global(qos: .userInitiated).async {
                if let problem = problem(at: path) {
                    continuation.yield(.unusable(problem))
                } else {
                    continuation.yield(.counting(0))
                    let count = countSongs(at: path, isCancelled: { cancelled.isSet }) {
                        continuation.yield(.counting($0))
                    }
                    continuation.yield(.counted(count))
                }
                continuation.finish()
            }
        }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }
}
