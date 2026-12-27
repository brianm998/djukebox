import SwiftUI
import DJukeboxCommon

fileprivate let ios_button_size: CGFloat = 60

// What the play/pause button shows, and the command a tap on it sends.
enum PlayPauseState: Equatable {
    case play, pause

    init(showsPlayButton: Bool) {
        self = showsPlayButton ? .play : .pause
    }

    var label: String { self == .play ? "Play" : "Pause" }
    var symbol: String { self == .play ? "play.fill" : "pause.fill" }
    var glyph: String { self == .play ? "\u{25B6}" : "\u{23F8}" }

    @MainActor
    func send(with trackFetcher: TrackFetcher) async {
        switch self {
        case .play:
            await trackFetcher.perform("Couldn't resume playing") { _ = try await $0.resumePlaying() }
        case .pause:
            await trackFetcher.perform("Couldn't pause") { _ = try await $0.pausePlaying() }
        }
    }
}

public struct PlayPauseButton: View {
    var trackFetcher: TrackFetcher
    @Environment(\.motion) private var motion

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }

    public var body: some View {
        // the tap sends what is shown, even part way through the change
        let state = PlayPauseState(showsPlayButton: trackFetcher.showsPlayButton)
        Button(action: {
            Task { await state.send(with: trackFetcher) }
        }) {
            icon(state)
                .animation(motion.fast, value: state)
                // a new queue's first state is shown at once
                .id(trackFetcher.queueSource)
                .animation(nil, value: trackFetcher.queueSource)
        }
        .buttonStyle(.plain)
        .foregroundStyle(DJTheme.neonCyan)
        .accessibilityLabel(state.label)
    }

    private func icon(_ state: PlayPauseState) -> some View {
        #if os(iOS)
        Image(systemName: state.symbol)
            .resizable()
            .contentTransition(.symbolEffect(.replace))
            .frame(width: ios_button_size, height: ios_button_size)
        #else
        ZStack {
            Text(state.glyph).font(.largeTitle)
                .id(state)
                .transition(.opacity)
        }
        #endif
    }
}

// Which form the time remaining takes, and for which queue. It fades only when
// the form changes within one queue: not on the first value, nor on the first
// after a reconnect or a switch of queues, and never as the time counts down.
struct TimeRemainingMotion: Equatable {
    enum Form: Equatable { case hidden, times, forever }

    let source: UUID?
    let form: Form

    init(source: UUID?, playForever: Bool?, totalDuration: TimeInterval) {
        self.source = source
        self.form = playForever == true ? .forever : totalDuration > 0 ? .times : .hidden
    }

    func fades(since previous: Self?) -> Bool {
        source != nil && previous?.source == source && previous?.form != form
    }
}

public extension View {
    // For the row holding the time remaining.
    func timeRemainingMotion(_ trackFetcher: TrackFetcher) -> some View {
        modifier(TimeRemainingRow(trackFetcher: trackFetcher))
    }
}

private struct TimeRemainingRow: ViewModifier {
    let trackFetcher: TrackFetcher
    @Environment(\.motion) private var motion
    @State private var previous: TimeRemainingMotion?

    func body(content: Content) -> some View {
        let shown = TimeRemainingMotion(source: trackFetcher.queueSource,
                                        playForever: trackFetcher.playForever,
                                        totalDuration: trackFetcher.progress.totalDuration)
        content
            .animation(shown.fades(since: previous) ? motion.normal : nil, value: shown)
            .onChange(of: shown, initial: true) { previous = shown }
    }
}

public struct SkipCurrentTrackButton: View {
    var trackFetcher: TrackFetcher

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }
    
    public var body: some View {
        Button(action: {
            let sha1 = self.trackFetcher.currentTrack?.SHA1 ?? ""
            Task {
                await self.trackFetcher.perform("Couldn't skip the track") {
                    _ = try await $0.stopPlayingTrack(withHash: sha1, atIndex: -1)
                }
            }
        }) {
            #if os(iOS)
            Image(systemName: "stop.fill")
              .resizable()
              .frame(width: ios_button_size, height: ios_button_size)
            #else
            Text("\u{23F9}").font(.largeTitle) // stop
            #endif
        }.buttonStyle(.plain)
        .foregroundStyle(DJTheme.neonMagenta)
    }
}

public struct PlayRandomTrackButton: View {
    var trackFetcher: TrackFetcher
    
    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }
    
    public var body: some View {
        Button(action: {
            self.trackFetcher.playRandomTrack()
        }) {
            Text("Random")
        }
    }
}

public struct PlayNewRandomTrackButton: View {
    var trackFetcher: TrackFetcher
    
    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }
    
    public var body: some View {
        Button(action: {
            self.trackFetcher.playNewRandomTrack()
        }) {
            Text("New Random")
        }
    }
}

// The Play Forever switch of the queue being watched (a checked item in a menu);
// nothing for a server without it.
public struct PlayForeverToggle: View {
    var trackFetcher: TrackFetcher

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }

    public var body: some View {
        if let isOn = trackFetcher.playForever {
            Toggle("Play Forever", isOn: Binding(get: { isOn }, set: { enabled in
                Task { await trackFetcher.setPlayForever(enabled) }
            }))
            .fixedSize()
        }
    }
}

public struct ShuffleQueueButton: View {
    var trackFetcher: TrackFetcher
    
    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }
    
    public var body: some View {
        Button(action: {
            self.trackFetcher.shuffleQueue()
        }) {
            Text("Shuffle Q")
        }
    }
}

public struct ClearQueueButton: View {
    var trackFetcher: TrackFetcher
    
    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }
    
    public var body: some View {
        Button(action: { self.trackFetcher.clearPlayingQueue() }) {
            Text("Clear Q")
              .foregroundStyle(DJTheme.neonMagenta)
        }
    }
}

public struct RefreshTracksFromServerButton: View {
    var trackFetcher: TrackFetcher
    
    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }
    
    public var body: some View {
        Button(action: { self.trackFetcher.refreshTracksForUser() }) {
            Text("Refresh")
        }
    }
}

public struct RefreshQueueButton: View {
    var trackFetcher: TrackFetcher

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }

    public var body: some View {
        Button(action: { self.trackFetcher.refreshQueue(reportingFailure: true) }) {
            Text("Refresh Q")
        }
    }
}

public struct PlayUntilButton: View {
    var trackFetcher: TrackFetcher
    @State private var showingPicker = false

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }

    public var body: some View {
        Button("Play Until") { showingPicker = true }
        .sheet(isPresented: $showingPicker) {
            PlayUntilSheet(trackFetcher: trackFetcher, isPresented: $showingPicker)
        }
    }
}

// "Play until a wall-clock time" picker, factored out of PlayUntilButton so it can
// also be presented from a menu (a .sheet attached inside a macOS Menu won't fire).
public struct PlayUntilSheet: View {
    var trackFetcher: TrackFetcher
    @Binding var isPresented: Bool
    @State private var selectedTime = Date()

    public init(trackFetcher: TrackFetcher, isPresented: Binding<Bool>) {
        self.trackFetcher = trackFetcher
        self._isPresented = isPresented
    }

    public var body: some View {
        VStack(spacing: 24) {
            Text("Play Until").font(.headline).foregroundStyle(DJTheme.textPrimary)
            #if os(iOS)
            DatePicker("", selection: $selectedTime, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                .labelsHidden()
                .datePickerStyle(.wheel)
            #else
            DatePicker("", selection: $selectedTime, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                .labelsHidden()
                .datePickerStyle(.graphical)
                .frame(maxWidth: 360)
            #endif
            HStack {
                Button("Cancel") { isPresented = false }
                    .buttonStyle(.bordered).tint(DJTheme.neonMagenta)
                Spacer()
                Button("Confirm") {
                    trackFetcher.playUntil(date: selectedTime)
                    isPresented = false
                }
                .buttonStyle(.borderedProminent).tint(DJTheme.neonViolet)
            }
        }
        .padding()
        .frame(minWidth: 320)
        .background(DJTheme.screenGradient)
        .tint(DJTheme.neonCyan)
        .preferredColorScheme(.dark)
        .onAppear { selectedTime = Date().addingTimeInterval(3600) }
    }
}

public struct PlayForButton: View {
    var trackFetcher: TrackFetcher
    @State private var showingPicker = false

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }

    public var body: some View {
        Button("Play For") { showingPicker = true }
        .sheet(isPresented: $showingPicker) {
            PlayForSheet(trackFetcher: trackFetcher, isPresented: $showingPicker)
        }
    }
}

// "Play for a duration" picker, factored out of PlayForButton for the same reason
// as PlayUntilSheet — so a menu item can present it.
public struct PlayForSheet: View {
    var trackFetcher: TrackFetcher
    @Binding var isPresented: Bool
    @State private var hours = 1
    @State private var minutes = 0

    public init(trackFetcher: TrackFetcher, isPresented: Binding<Bool>) {
        self.trackFetcher = trackFetcher
        self._isPresented = isPresented
    }

    public var body: some View {
        VStack(spacing: 24) {
            Text("Play For").font(.headline).foregroundStyle(DJTheme.textPrimary)
            #if os(iOS)
            HStack(spacing: 0) {
                Picker("Hours", selection: $hours) {
                    ForEach(0...23, id: \.self) { h in Text("\(h)h").tag(h) }
                }
                .pickerStyle(.wheel)
                .frame(width: 100)
                Picker("Minutes", selection: $minutes) {
                    ForEach(0...59, id: \.self) { m in Text("\(m)m").tag(m) }
                }
                .pickerStyle(.wheel)
                .frame(width: 100)
            }
            #else
            HStack(spacing: 16) {
                Stepper("\(hours)h", value: $hours, in: 0...23)
                Stepper("\(minutes)m", value: $minutes, in: 0...59)
            }
            .frame(minWidth: 240)
            #endif
            HStack {
                Button("Cancel") { isPresented = false }
                    .buttonStyle(.bordered).tint(DJTheme.neonMagenta)
                Spacer()
                Button("Confirm") {
                    let duration = TimeInterval(hours * 3600 + minutes * 60)
                    trackFetcher.playUntil(date: Date().addingTimeInterval(duration))
                    isPresented = false
                }
                .buttonStyle(.borderedProminent).tint(DJTheme.neonViolet)
            }
        }
        .padding()
        .frame(minWidth: 320)
        .background(DJTheme.screenGradient)
        .tint(DJTheme.neonCyan)
        .preferredColorScheme(.dark)
    }
}

// What the volume sheet has auditioned, and on which track, so that dismissing
// it restores that track only.
struct VolumeAudition {
    let trackSHA1: String?
    private(set) var originalDecibels: Double
    var auditioned = false
    var committed = false
    private var appliedSavedGain = false

    init(trackSHA1: String? = nil, originalDecibels: Double = 0) {
        self.trackSHA1 = trackSHA1
        self.originalDecibels = originalDecibels
    }

    // Takes this track's freshly fetched gain as the level to restore, once.
    // Returns the value the slider should show, unless the user has moved it.
    mutating func savedGainArrived(_ gain: SavedGain?, dragging: Bool) -> Double? {
        guard !appliedSavedGain, let gain, gain.sha1 == trackSHA1 else { return nil }
        appliedSavedGain = true
        originalDecibels = gain.decibels
        return auditioned || dragging ? nil : gain.decibels
    }

    // what to put back on dismissal, if anything
    var restore: (sha1: String, decibels: Double)? {
        guard auditioned, !committed, let trackSHA1 else { return nil }
        return (trackSHA1, originalDecibels)
    }
}

// The volume-boost sheet content, shared by the Mac/iPad button and the iPhone
// action-sheet entry. Dragging the slider auditions the gain LIVE on the
// currently-playing track (server-side); picking a scope persists it. The slider
// pre-fills with the track's saved gain, and Cancel reverts the live audition.
public struct TrackVolumeSheet: View {
    var trackFetcher: TrackFetcher
    @Binding var isPresented: Bool
    @State private var decibels: Double = 0
    @State private var userInteracting = false
    @State private var audition = VolumeAudition()
    @State private var saving = false
    @State private var saveFailure: String?
    // user-adjustable slider range (dB), defaulting to a -8 … +12 span. The +/-
    // buttons above each end widen or narrow it, kept within the ±24 dB the audio
    // pipeline allows.
    @State private var lowerBound: Double = -8
    @State private var upperBound: Double = 12
    private let rangeStep: Double = 1     // dB each +/- tap moves an end
    private let minSpan: Double = 4       // smallest span so the ends can't cross
    private let boundLimit: Double = 24   // audio pipeline clamps gain to ±24 dB

    public init(trackFetcher: TrackFetcher, isPresented: Binding<Bool>) {
        self.trackFetcher = trackFetcher
        self._isPresented = isPresented
    }

    public var body: some View {
        VStack(spacing: 20) {
            if let track = trackFetcher.currentTrack {
                Text("Boost Volume").font(.headline).foregroundStyle(DJTheme.textPrimary)
                Text(track.Title).font(.subheadline).foregroundStyle(DJTheme.textSecondary)

                VStack(spacing: 6) {
                    // a -/+ pair above each end to narrow or widen that end of the range
                    HStack {
                        rangeAdjuster(minus: { adjustLower(by: -rangeStep) },
                                      plus:  { adjustLower(by:  rangeStep) })
                        Spacer()
                        rangeAdjuster(minus: { adjustUpper(by: -rangeStep) },
                                      plus:  { adjustUpper(by:  rangeStep) })
                    }
                    HStack {
                        Image(systemName: "speaker.fill").foregroundStyle(DJTheme.textSecondary)
                        // reduction as well as boost, over the user-adjustable range
                        Slider(value: $decibels, in: lowerBound...upperBound, step: 0.5,
                               onEditingChanged: { editing in userInteracting = editing })
                          .frame(minWidth: 200)
                          .tint(DJTheme.neonCyan)
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(DJTheme.textSecondary)
                        // total range at the end of the bar, updating as the ends move
                        Text(String(format: "%+g…%+g dB", lowerBound, upperBound))
                          .font(.caption).monospacedDigit().foregroundStyle(DJTheme.textSecondary)
                    }
                }
                Text(String(format: "%+.1f dB", decibels)).monospacedDigit().foregroundStyle(DJTheme.textPrimary)

                Text("Apply to:").font(.subheadline).foregroundStyle(DJTheme.textSecondary)
                VStack(alignment: .leading, spacing: 8) {
                    scopeRow("This Track:", track.Title, .track, track)
                    if let album = track.Album {
                        scopeRow("This Album:", album, .album, track)
                    }
                    scopeRow("This Artist:", track.Artist, .artist, track)
                }
                .disabled(saving)

                if saving {
                    ProgressView().controlSize(.small)
                } else if let saveFailure {
                    Label(saveFailure, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button("Cancel") { isPresented = false }
                    .buttonStyle(.bordered).tint(DJTheme.neonMagenta)
            } else {
                Text("Nothing playing").foregroundStyle(DJTheme.textSecondary)
                Button("Cancel") { isPresented = false }
                    .buttonStyle(.bordered).tint(DJTheme.neonMagenta)
            }
        }
        .padding()
        .frame(minWidth: 300)
        .background(DJTheme.screenGradient)
        .tint(DJTheme.neonCyan)
        .preferredColorScheme(.dark)
        .onChange(of: decibels) { _, newValue in
            // live-audition on every step so the user hears the change while
            // dragging — but only for real drags, not the programmatic prefill
            // (which would otherwise briefly reset an already-boosted track)
            if userInteracting {
                audition.auditioned = true
                trackFetcher.previewVolume(decibels: newValue)
            }
        }
        .onChange(of: trackFetcher.savedGain) { _, saved in
            if let value = audition.savedGainArrived(saved, dragging: userInteracting) {
                ensureBoundsContain(value)
                decibels = value
            }
        }
        // the sheet now shows the new track, so start over for it
        .onChange(of: trackFetcher.currentTrack?.SHA1) { open() }
        .onAppear {
            userInteracting = false
            open()
        }
        .onDisappear {
            // if the user auditioned a level but didn't save it (Cancel, or swipe
            // to dismiss), restore the level of the track it was auditioned on
            if let restore = audition.restore {
                Task {
                    await trackFetcher.restoreVolume(decibels: restore.decibels,
                                                     ifStillPlaying: restore.sha1)
                }
            }
        }
    }

    private func open() {
        let sha1 = trackFetcher.currentTrack?.SHA1
        // best-effort immediate prefill from the last-known value…
        let cached = trackFetcher.savedGain.flatMap { $0.sha1 == sha1 ? $0.decibels : nil } ?? 0
        audition = VolumeAudition(trackSHA1: sha1, originalDecibels: cached)
        ensureBoundsContain(cached)
        decibels = cached
        saveFailure = nil
        // …then fetch THIS track's saved gain by its sha1 (onChange applies it)
        if let sha1 {
            trackFetcher.refreshSavedGain(forHash: sha1)
        }
    }

    // One "This X:  <name>" row that applies the current slider value to that scope.
    private func scopeRow(_ label: String, _ name: String,
                          _ scope: VolumeScope, _ track: AudioTrack) -> some View {
        Button { apply(scope, track) } label: {
            HStack(spacing: 8) {
                Text(label).frame(width: 84, alignment: .trailing)
                Text(name).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
        }
    }

    // The sheet stays up until the server has saved the level.
    private func apply(_ scope: VolumeScope, _ track: AudioTrack) {
        let restore = audition.restore
        // while saving, dismissing must not undo what is being saved
        audition.committed = true
        saving = true
        saveFailure = nil
        let level = decibels   // the level as tapped, not as the slider moves on
        Task {
            let saved = await trackFetcher.setVolume(decibels: level, scope: scope, for: track)
            saving = false
            if saved {
                isPresented = false
            } else if isPresented {
                audition.committed = false
                saveFailure = trackFetcher.userError?.message
            } else if let restore {
                // dismissed while saving, and nothing was saved
                await trackFetcher.restoreVolume(decibels: restore.decibels,
                                                 ifStillPlaying: restore.sha1)
            }
        }
    }

    // A "-  +" pair that steps one end of the slider's range.
    private func rangeAdjuster(minus: @escaping () -> Void,
                               plus: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Button(action: minus) { Image(systemName: "minus.circle") }
            Button(action: plus)  { Image(systemName: "plus.circle") }
        }
        .buttonStyle(.plain)
    }

    // Move the reduction (low) end, kept within -24…0 and a minSpan gap below the top.
    private func adjustLower(by delta: Double) {
        let v = max(-boundLimit, min(0, lowerBound + delta))
        lowerBound = min(v, upperBound - minSpan)
        decibels = max(lowerBound, min(upperBound, decibels))
    }

    // Move the boost (high) end, kept within 0…+24 and a minSpan gap above the bottom.
    private func adjustUpper(by delta: Double) {
        let v = max(0, min(boundLimit, upperBound + delta))
        upperBound = max(v, lowerBound + minSpan)
        decibels = max(lowerBound, min(upperBound, decibels))
    }

    // Widen the range so a saved/prefilled gain sits inside it (else the slider
    // thumb would pin to an end and misrepresent the stored value). Whichever end
    // the value is past is moved out to the value exactly.
    private func ensureBoundsContain(_ value: Double) {
        if value < lowerBound { lowerBound = max(-boundLimit, value) }
        if value > upperBound { upperBound = min(boundLimit, value) }
    }
}

// A short signed dB label for a gain (e.g. "+6 dB", "-2 dB"), or nil at 0 dB.
public func volumeGainLabel(_ decibels: Double) -> String? {
    guard decibels != 0 else { return nil }
    return String(format: "%+g dB", decibels)
}

// A short label for the master attenuation: "Full" at (or effectively at) 0 dB,
// else a whole-dB cut like "-12 dB" (rounded so it never shows "-0 dB").
public func masterVolumeLabel(_ decibels: Double) -> String {
    let rounded = decibels.rounded()
    return rounded >= 0 ? "Full" : String(format: "%.0f dB", rounded)
}

// The top-level master volume control: one global attenuation that only cuts from
// full volume (0 dB) down to a floor, applied on top of every per-track/album/
// artist gain. Dragging auditions live; releasing persists it to the server.
// Shared by the Mac/iPad button rows and the iPhone controls.
public struct MasterVolumeControl: View {
    var trackFetcher: TrackFetcher
    private let floor: Double = -30   // reduction-only: -30 dB … 0 dB (full, right end)

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }

    public var body: some View {
        HStack(spacing: 6) {
            Text("Master").font(.caption).foregroundStyle(DJTheme.textSecondary)
            Image(systemName: "speaker.fill").foregroundStyle(DJTheme.textSecondary)
            // full volume sits at the right end (0 dB); dragging left attenuates.
            // The binding auditions on every step; onEditingChanged persists on release.
            Slider(value: Binding(get: { trackFetcher.masterGainDB },
                                  set: { trackFetcher.previewMasterGain(decibels: $0) }),
                   in: floor...0, step: 0.5,
                   onEditingChanged: { editing in
                       if !editing { trackFetcher.commitMasterGain() }
                   })
              .frame(minWidth: 120)
              .tint(DJTheme.neonCyan)
            Image(systemName: "speaker.wave.3.fill").foregroundStyle(DJTheme.textSecondary)
            Text(masterVolumeLabel(trackFetcher.masterGainDB))
              .font(.caption).monospacedDigit().foregroundStyle(DJTheme.textPrimary)
              .frame(width: 52, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        // macOS squares everything off (only the window itself is rounded); iOS
        // keeps the pill-shaped capsule.
        #if os(macOS)
        .background(Rectangle().fill(DJTheme.panel.opacity(0.5)))
        .overlay(Rectangle().strokeBorder(DJTheme.neonGradient, lineWidth: 1))
        #else
        .background(Capsule().fill(DJTheme.panel.opacity(0.5)))
        .overlay(Capsule().strokeBorder(DJTheme.neonGradient, lineWidth: 1))
        #endif
        .onAppear { trackFetcher.refreshMasterGain() }
    }
}

// Boosts the volume of the currently-playing track (Mac / iPad). Opens the shared
// TrackVolumeSheet. On iPhone the same sheet is reached from the "Actions" menu.
public struct TrackVolumeButton: View {
    var trackFetcher: TrackFetcher
    @State private var showingPicker = false

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
    }

    public var body: some View {
        Button(action: { showingPicker = true }) {
            if let label = volumeGainLabel(trackFetcher.currentTrackGainDB) {
                Text("Volume  \(label)")
            } else {
                Text("Volume")
            }
        }
        .disabled(trackFetcher.currentTrack == nil)
        .sheet(isPresented: $showingPicker) {
            TrackVolumeSheet(trackFetcher: trackFetcher, isPresented: $showingPicker)
        }
    }
}

