import ActivityKit
import DJukeboxLiveActivityShared
import SwiftUI
import WidgetKit

/// Colours copied from the client's DJTheme (the extension doesn't link the client).
enum LAColor {
    static let background = Color(hex: 0x0B0620)
    static let neonMagenta = Color(hex: 0xEF0FFD)
    static let neonCyan = Color(hex: 0x12DBFF)
    static let textPrimary = Color(hex: 0xF3E9FF)
    static let textSecondary = Color(hex: 0xB9A8E0)
    static let good = Color(hex: 0x2BFF88)
    static let warn = Color(hex: 0xFFD54A)
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255)
    }
}

struct DJukeboxLiveActivity: Widget {
    var body: some WidgetConfiguration {
        djukeboxActivityConfiguration().smallActivityFamilyIfAvailable()
    }
}

extension WidgetConfiguration {
    /// iOS 18+ also offers the compact `.small` layout used by the CarPlay dashboard
    /// and Apple Watch; older systems keep the lock screen layout only. A plain
    /// function (not a result builder) so the `#available` branch can pick the type.
    @MainActor func smallActivityFamilyIfAvailable() -> some WidgetConfiguration {
        if #available(iOS 18.0, *) {
            return supplementalActivityFamilies([.small])
        } else {
            return self
        }
    }
}

@MainActor private func djukeboxActivityConfiguration() -> some WidgetConfiguration {
    ActivityConfiguration(for: DJukeboxActivityAttributes.self) { context in
        FamilyAwareView(state: context.state, isStale: context.isStale)
            .activityBackgroundTint(LAColor.background)
            .activitySystemActionForegroundColor(LAColor.neonCyan)
    } dynamicIsland: { context in
        DynamicIsland {
            DynamicIslandExpandedRegion(.center) {
                LockScreenView(state: context.state, isStale: context.isStale, condensed: true)
            }
        } compactLeading: {
            Image(systemName: context.state.mode == .local ? "iphone" : "server.rack")
                .foregroundStyle(LAColor.neonCyan)
        } compactTrailing: {
            Image(systemName: context.state.isPlaying ? "play.fill" : "pause.fill")
                .foregroundStyle(LAColor.neonMagenta)
        } minimal: {
            Image(systemName: "music.note")
                .foregroundStyle(LAColor.neonMagenta)
        }
        .keylineTint(LAColor.neonMagenta)
    }
}

/// Picks the compact layout for the `.small` activity family, else the lock screen one.
struct FamilyAwareView: View {
    let state: DJukeboxActivityContentState
    let isStale: Bool

    var body: some View {
        if #available(iOS 18.0, *) {
            FamilySwitch(state: state, isStale: isStale)
        } else {
            LockScreenView(state: state, isStale: isStale)
        }
    }
}

@available(iOS 18.0, *)
private struct FamilySwitch: View {
    @Environment(\.activityFamily) private var family
    let state: DJukeboxActivityContentState
    let isStale: Bool

    var body: some View {
        switch family {
        case .small:
            CompactActivityView(state: state, isStale: isStale)
        default:
            LockScreenView(state: state, isStale: isStale)
        }
    }
}

/// Large-type title, artist and play/pause state for the CarPlay dashboard.
struct CompactActivityView: View {
    let state: DJukeboxActivityContentState
    var isStale = false

    var body: some View {
        let shown = state.displayed(isStale: isStale)
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(state.hasTrack ? (shown.title ?? "Unknown") : "Nothing playing")
                    .font(.headline)
                    .foregroundStyle(LAColor.textPrimary)
                    .lineLimit(1)
                if state.hasTrack, let artist = shown.artist {
                    Text(artist).font(.subheadline)
                        .foregroundStyle(LAColor.textSecondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: state.isPlaying ? "play.fill" : "pause.fill")
                .font(.title2)
                .foregroundStyle(LAColor.neonMagenta)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .opacity(shown.showStale ? 0.5 : 1)
    }
}

struct LockScreenView: View {
    let state: DJukeboxActivityContentState
    var isStale = false
    var condensed = false

    var body: some View {
        let shown = state.displayed(isStale: isStale)
        VStack(alignment: .leading, spacing: condensed ? 6 : 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(state.hasTrack ? (shown.title ?? "Unknown") : "Nothing playing")
                    .font(.headline)
                    .foregroundStyle(LAColor.textPrimary)
                    .lineLimit(1)
                if state.hasTrack {
                    if let artist = shown.artist {
                        Text(artist).font(.subheadline)
                            .foregroundStyle(LAColor.textSecondary).lineLimit(1)
                    }
                    if !condensed, let album = shown.album {
                        Text(album).font(.caption)
                            .foregroundStyle(LAColor.textSecondary).lineLimit(1)
                    }
                }
            }
            if let range = shown.progress {
                ProgressView(timerInterval: range, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
                .tint(LAColor.neonCyan)
            }
            HStack(spacing: 16) {
                Button(intent: PlayPauseIntent()) {
                    Image(systemName: state.isPlaying ? "pause.fill" : "play.fill")
                }
                Button(intent: StopIntent()) {
                    Image(systemName: "stop.fill")
                }
                Spacer()
                ModeToggle(mode: state.mode, server: state.server)
            }
            .font(.title3)
            .buttonStyle(.plain)
            .foregroundStyle(LAColor.neonCyan)
            if shown.showStale {
                Button(intent: RefreshIntent()) {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.caption2)
                        .foregroundStyle(LAColor.warn)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(condensed ? 0 : 16)
        .opacity(shown.showStale ? 0.5 : 1)
    }
}

struct ModeToggle: View {
    let mode: DJukeboxActivityMode
    let server: DJukeboxActivityServerStatus

    var body: some View {
        HStack(spacing: 4) {
            Button(intent: ToggleModeIntent(toLocal: false)) {
                HStack(spacing: 4) {
                    Text("Server")
                    if mode == .server, let color = dotColor {
                        Circle().fill(color).frame(width: 8, height: 8)
                    }
                }
                .modeChip(selected: mode == .server)
            }
            Button(intent: ToggleModeIntent(toLocal: true)) {
                Text("Local").modeChip(selected: mode == .local)
            }
        }
        .buttonStyle(.plain)
    }

    private var dotColor: Color? {
        switch server {
        case .available: return LAColor.good
        case .searching: return LAColor.warn
        case .unavailable, .unknown: return nil
        }
    }
}

private extension View {
    func modeChip(selected: Bool) -> some View {
        self.font(.caption.weight(.semibold))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .foregroundStyle(selected ? LAColor.background : LAColor.textSecondary)
            .background(Capsule().fill(selected ? LAColor.neonCyan : Color.white.opacity(0.1)))
    }
}
