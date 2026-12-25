//
//  LayoutStore.swift
//  DJukeboxClient
//
//  Tiny persistence primitive for the macOS dockable-panel layout. Stores opaque
//  Data so the (Codable) layout model can live in the app/panel layer without the
//  library depending on it. Mirrors PairingStore / RuntimeState: Codable JSON on
//  disk under ~/Library/.../State/, via LocalCache.
//

import Foundation
import DJukeboxCommon

// The file is the ClientEnvironment's; a nil URL reads and writes nothing.
public enum LayoutStorage {
    public static func loadData(from url: URL?) -> Data? {
        guard let url else { return nil }
        return try? Data(contentsOf: url)
    }

    public static func save(_ data: Data, to url: URL?) {
        guard let url else { return }
        do {
            try data.write(to: url)
        } catch {
            Log.e("could not save panel layout: \(error)")
        }
    }

    public static func clear(at url: URL?) {
        if let url { try? FileManager.default.removeItem(at: url) }
    }
}
