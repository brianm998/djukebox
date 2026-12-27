import Darwin
import Foundation

public enum ServerCheck {
    /// Whether a DJukebox server answers GET /version on this Mac.
    public static func answers(port: Int) async -> Bool {
        await answers(port: port, attempts: 10)
    }

    static func answers(port: Int, attempts: Int) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/version") else { return false }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]   // never through a proxy
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        for attempt in 1...max(1, attempts) {
            if let (data, response) = try? await session.data(from: url),
               (response as? HTTPURLResponse)?.statusCode == 200,
               isDJukebox(data)
            {
                return true
            }
            if attempt < attempts { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        }
        return false
    }

    static func isDJukebox(_ data: Data) -> Bool {
        struct Version: Decodable { let name: String }
        return (try? JSONDecoder().decode(Version.self, from: data))?.name == "DJukebox"
    }

    /// The name of the program a process runs, if it is still there.
    public static func programName(of pid: Int32) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let path = String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
        return (path as NSString).lastPathComponent
    }
}
