import SwiftUI

// Which build of the app is running, from its Info.plist. release_darwin.sh
// stamps the commit and its date; a local Xcode build has neither.
struct AppBuild: Equatable {
    let version: String?
    let build: String?
    let commit: String?
    let date: String?

    init(info: [String: Any]) {
        func value(_ key: String) -> String? {
            let string = info[key] as? String
            return string?.isEmpty == false ? string : nil
        }
        version = value("CFBundleShortVersionString")
        build = value("CFBundleVersion")
        commit = value("DJukeboxCommit")
        date = value("DJukeboxCommitDate")
    }

    static var current: AppBuild { AppBuild(info: Bundle.main.infoDictionary ?? [:]) }
}

// Whether the server is older than the app. Commit dates are compared, not build
// numbers: a server installed from source has none.
enum ServerStaleness {
    // what to tell the user, or nil when the server is not known to be older
    static func notice(app: AppBuild, answer: Result<ServerVersionInfo, Error>) -> String? {
        let server: String
        switch answer {
        case .success(let info):
            guard let appDate = parse(app.date), let serverDate = parse(info.date),
                  serverDate < appDate
            else { return nil }
            server = describe(info.version, info.build, info.commit, info.date)
        case .failure(let error):
            // only a server from before /version existed; unreachable, timed
            // out or refusing the token says nothing about its age
            guard case ServerConnectionError.badStatus(404, _) = error else { return nil }
            server = "too old to say which"
        }
        return "The server is older than this app. Server build: \(server). "
          + "App build: \(describe(app.version, app.build, app.commit, app.date)). "
          + "Updating the app does not update the server: on the server's Mac, run "
          + "djukebox_server/scripts/install_launch_agent.sh from an updated checkout "
          + "or a new release tarball."
    }

    private static func parse(_ date: String?) -> Date? {
        date.flatMap { ISO8601DateFormatter().date(from: $0) }
    }

    private static func describe(_ version: String?, _ build: String?,
                                 _ commit: String?, _ date: String?) -> String
    {
        var parts = [version ?? "unknown version"]
        if let build { parts.append("build \(build)") }
        if let commit { parts.append("commit \(commit)") }
        if let date { parts.append(String(date.prefix(10))) }
        return parts.joined(separator: ", ")
    }
}

/*
 One line saying which app version is running and, when there is a server to ask,
 that server's name and version, with a second line when the server is older
 than the app.

 The server is asked when the label appears (and again if the server changes), so
 nothing is added to the connect or Client startup paths.
 */
public struct VersionLabel: View {
    private let server: ServerType?
    @State private var serverInfo: ServerVersionInfo?
    @State private var staleNotice: String?
    @State private var showingDevices = false

    public init(server: ServerType? = nil) {
        self.server = server
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            versionLine
            #if os(iOS)
            ShareLink("Share playback log", item: PlaybackLog.shared.fileURL)
                .font(.caption)
                .buttonStyle(.borderless)
            #endif
            if let staleNotice {
                Text(staleNotice)
                    .font(.caption2)
                    .foregroundStyle(DJTheme.cachePartial)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var versionLine: some View {
        HStack(spacing: 8) {
            label
            // the paired-device screen hangs off this line, which every client shows
            if let devices = server as? PairedDeviceServing, server?.hasServer == true {
                Button("Devices") { showingDevices = true }
                    .font(.caption)
                    .buttonStyle(.borderless)
                    .sheet(isPresented: $showingDevices) {
                        PairedDevicesView(server: devices)
                    }
            }
        }
    }

    private var label: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(DJTheme.textSecondary)
            .lineLimit(1)
            .task(id: server?.url ?? "") {
                serverInfo = nil
                staleNotice = nil
                guard let server, server.hasServer else { return }
                // purely informational: on failure just show the app version
                let answer: Result<ServerVersionInfo, Error>
                do {
                    answer = .success(try await server.serverVersion())
                } catch {
                    answer = .failure(error)
                }
                guard !Task.isCancelled else { return }
                serverInfo = try? answer.get()
                staleNotice = ServerStaleness.notice(app: .current, answer: answer)
            }
    }

    private var text: String {
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        var parts = ["App \(appVersion ?? "unknown")"]
        if let serverInfo {
            parts.append("Server: \(serverInfo.name) \(serverInfo.version)")
        }
        return parts.joined(separator: " · ")
    }
}
