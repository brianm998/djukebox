//
//  WindowLayout.swift
//  DJukeboxClient
//
//  Codable model for the whole macOS workspace: one WindowLayout per window
//  (its frame + panel tree), all held in a LayoutStore persisted to disk.
//

#if os(macOS)
import Foundation
import CoreGraphics

public struct WindowLayout: Codable, Identifiable, Sendable {
    public let id: UUID
    public var frame: CGRect
    public var root: LayoutNode

    public init(id: UUID = UUID(), frame: CGRect, root: LayoutNode) {
        self.id = id
        self.frame = frame
        self.root = root
    }
}

public struct LayoutStore: Codable, Sendable {
    public var windows: [WindowLayout]

    public init(windows: [WindowLayout]) { self.windows = windows }

    public static func load(from url: URL? = nil) -> LayoutStore? {
        guard let data = LayoutStorage.loadData(from: url),
              let store = try? JSONDecoder().decode(LayoutStore.self, from: data)
        else { return nil }
        return store
    }

    // Encoding + the disk write happen off the main actor: self is a Sendable
    // value type, so a Task.detached can carry the snapshot there safely.
    public func save(to url: URL? = nil) async {
        guard let data = try? JSONEncoder().encode(self) else { return }
        await Task.detached { LayoutStorage.save(data, to: url) }.value
    }

    /// Write before returning, for a change that mustn't be lost to a quit.
    public func saveNow(to url: URL? = nil) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        LayoutStorage.save(data, to: url)
    }

    /// A fresh single-window workspace with the default panel arrangement.
    public static func defaultStore(frame: CGRect) -> LayoutStore {
        LayoutStore(windows: [WindowLayout(frame: frame, root: .defaultLayout())])
    }
}
#endif
