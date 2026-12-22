import Foundation
import DJukeboxCommon

// abstract super class for stuff that needs to be saved in local flash
public class LocalCache {
    
    internal static var libDir: URL? {
        if let libraryPathURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first {
            return libraryPathURL
        }
        return nil
    }

    //Creating a folder 
    internal static func urlForLibrary(appending: [String]) -> URL? {

        if let libDir = self.libDir {

            var path: URL = libDir

            for subdir in appending {
                path = path.appendingPathComponent(subdir)
            }
            
            if !FileManager.default.fileExists(atPath: path.path) {
                do {
                    try FileManager.default.createDirectory(at: path,
                                                            withIntermediateDirectories: true,
                                                            attributes: nil)
                    
                } catch let err {
                    Log.e("could not create directory \(path.path): \(err.localizedDescription)")
                }
            }

            return path
        }
        return nil
    }

    static let databaseName = "local_tracks.sqlite3"

    /// Moves the files of `legacy` into `destination` and returns the directory
    /// to use for this launch. Safe to run on every launch.
    ///
    /// The usual case is one rename of the whole directory, which either happens
    /// or doesn't: the database, its WAL and the audio never get separated. If it
    /// fails, `legacy` is used and the next launch tries again. When both
    /// directories exist, whatever is still in `legacy` is moved file by file.
    static func migrateDirectory(from legacy: URL, to destination: URL) -> URL {
        let files = FileManager.default
        func createDestination(_ url: URL) {
            do {
                try files.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                Log.e("could not create directory \(url.path): \(error)")
            }
        }

        guard files.fileExists(atPath: legacy.path) else {
            createDestination(destination)
            return destination
        }
        if !files.fileExists(atPath: destination.path) {
            createDestination(destination.deletingLastPathComponent())
            do {
                try files.moveItem(at: legacy, to: destination)
                Log.i("moved \(legacy.path) to \(destination.path)")
                return destination
            } catch {
                Log.e("could not move \(legacy.path), still using it: \(error)")
                return legacy
            }
        }

        // never pair a database with another database's WAL
        let hasDatabase = files.fileExists(atPath: destination.appendingPathComponent(databaseName).path)
        let names = (try? files.contentsOfDirectory(atPath: legacy.path)) ?? []
        // longest first, so the -wal and -shm files go before the database itself
        for name in names.sorted(by: { $0.count > $1.count }) {
            let isDatabase = name.hasPrefix(databaseName)
            if isDatabase && hasDatabase { continue }
            let source = legacy.appendingPathComponent(name)
            let target = destination.appendingPathComponent(name)
            do {
                if files.fileExists(atPath: target.path) {
                    // the same SHA1 means the same audio; drop the old copy
                    if name.hasSuffix(".mp3") { try files.removeItem(at: source) }
                } else {
                    try files.moveItem(at: source, to: target)
                }
            } catch {
                Log.e("could not move \(source.path): \(error)")
            }
        }
        if (try? files.contentsOfDirectory(atPath: legacy.path))?.isEmpty == true {
            try? files.removeItem(at: legacy)
        }
        return destination
    }

    static func excludeFromBackup(_ url: URL) {
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try url.setResourceValues(values)
        } catch {
            Log.e("could not exclude \(url.path) from backup: \(error)")
        }
    }
}

