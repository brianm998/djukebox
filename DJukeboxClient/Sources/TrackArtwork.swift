import AVFoundation
import Foundation

// Loads embedded cover art (ID3 APIC, MP4 covr, via the common artwork key) from
// downloaded audio files. Platform-neutral: it returns encoded image bytes and the
// UI layer makes a UIImage. Art is cached per album (artist + album), and files
// without art are remembered so they are not opened again.
public actor TrackArtwork {
    public static let shared = TrackArtwork()

    public static func key(artist: String, album: String?) -> String {
        "\(artist)\u{1F}\(album ?? "")"
    }

    // counts real file loads, for tests
    public private(set) var loadCount = 0

    private var found: [String: Data] = [:]
    private var missing: Set<URL> = []
    private var order: [String] = []
    private let capacity: Int

    public init(capacity: Int = 64) {
        self.capacity = capacity
    }

    // `fileURLs` are tried in order until one carries art
    public func artwork(forKey key: String, fileURLs: [URL]) async -> Data? {
        if let data = found[key] { return data }
        for url in fileURLs where !missing.contains(url) {
            loadCount += 1
            if let data = await Self.loadEmbeddedArtwork(from: url) {
                // another load of this key may have finished while we waited
                if found.updateValue(data, forKey: key) == nil {
                    order.append(key)
                    if order.count > capacity { found[order.removeFirst()] = nil }
                }
                return data
            }
            missing.insert(url)
        }
        return nil
    }

    public func cachedArtwork(forKey key: String) -> Data? { found[key] }

    public static func loadEmbeddedArtwork(from url: URL) async -> Data? {
        let asset = AVURLAsset(url: url)
        do {
            let items = try await asset.load(.commonMetadata)
            let artwork = AVMetadataItem.metadataItems(from: items,
                                                       filteredByIdentifier: .commonIdentifierArtwork)
            for item in artwork {
                if let data = try await item.load(.dataValue), !data.isEmpty { return data }
            }
        } catch {
            return nil
        }
        return nil
    }
}
