import SwiftUI

// A failed user action, to be shown to the user. Every report gets a new id, so
// the same failure twice in a row is shown (and timed) again.
public struct UserError: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let message: String
}

// What to tell the user about an error.
func userDescription(of error: Error) -> String {
    switch error {
    case ServerConnectionError.notConnected:
        return "Not connected to a server."
    case ServerConnectionError.badStatus(401, _):
        return "This device is no longer paired with the server."
    case ServerConnectionError.badStatus(let status, let reason):
        return reason ?? "The server answered with error \(status)."
    case AudioPlayerError.trackNotFound:
        return "The track wasn't found."
    case AudioPlayerError.noTrackAvailable:
        return "There is no track available to play."
    case AudioPlayerError.moveFailed:
        return "The queue has changed."
    default:
        return error.localizedDescription
    }
}

// The one error banner, fed by the track fetcher. It goes away when tapped, or
// by itself after a while.
public struct ErrorBanner: View {
    var trackFetcher: TrackFetcher
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.motion) private var motion

    private struct Showing: Equatable {
        let id: UUID?
        let active: Bool
    }

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }

    // what the banner animates on: each report, even of the same failure
    static func key(_ trackFetcher: TrackFetcher) -> UUID? { trackFetcher.userError?.id }

    public var body: some View {
        let shown = Self.key(trackFetcher)
        // a ZStack, not a Group: it stays while there is no error, to animate one in
        ZStack {
            if let error = trackFetcher.userError {
                // slides in and out; a second error only fades over the first
                ZStack {
                    Button(action: { trackFetcher.dismissError() }) {
                        Label(error.message, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(DJTheme.textPrimary)
                            .multilineTextAlignment(.leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(RoundedRectangle(cornerRadius: 10).fill(DJTheme.panel))
                            .overlay(RoundedRectangle(cornerRadius: 10)
                                        .strokeBorder(Color.orange, lineWidth: 1.5))
                    }
                    .buttonStyle(.plain)
                    .padding(12)
                    .id(error.id)
                    .transition(StatusFade())
                }
                .transition(MoveTransition(edge: .top).combined(with: StatusFade()))
            }
        }
        .animation(motion.normal, value: shown)
        // a failure while the app is in the background (the lock screen buttons)
        // waits there until the app is in front
        .task(id: Showing(id: trackFetcher.userError?.id, active: scenePhase != .background)) {
            guard let id = trackFetcher.userError?.id, scenePhase != .background else { return }
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, trackFetcher.userError?.id == id else { return }
            trackFetcher.dismissError()
        }
    }
}

public extension View {
    func errorBanner(for trackFetcher: TrackFetcher) -> some View {
        overlay(alignment: .top) { ErrorBanner(trackFetcher: trackFetcher) }
    }
}
