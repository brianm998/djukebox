import SwiftUI
import DJukeboxClient

// Replaces the old "Offline" toggle. In offline mode (no server) it offers to
// "Scan" for one; while connected it shows "Local", which drops back to offline.
public struct OfflineScanButton: View {
    var trackFetcher: TrackFetcher
    let onScan: () -> Void
    let onGoOffline: () -> Void

    public init(trackFetcher: TrackFetcher,
                onScan: @escaping () -> Void,
                onGoOffline: @escaping () -> Void)
    {
        self.trackFetcher = trackFetcher
        self.onScan = onScan
        self.onGoOffline = onGoOffline
    }

    public var body: some View {
        if trackFetcher.useLocalContentOnly {
            Button(action: onScan) {
                Text("Scan").underline().foregroundStyle(DJTheme.neonCyan)
            }
        } else {
            Button(action: {
                // ServerBrowser.switchToLocal remembers the play-local choice,
                // forces the local queue and goes offline
                self.onGoOffline()
            }) {
                Text("Local").underline().foregroundStyle(DJTheme.neonCyan)
            }
        }
    }
}

// hidden while nothing is queued; ∞ while Play Forever is on
public struct VerticalPlayingTimeRemainingView: View {
    var trackFetcher: TrackFetcher
    var progress: PlaybackProgress

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
        self.progress = trackFetcher.progress
    }

    public var body: some View {
        if trackFetcher.playForever == true {
            Text("\u{221E}")
                .font(.title)
                .accessibilityLabel("Playing forever, no finish time")
        } else if progress.totalDuration > 0 {
            VStack {
                Text(format(duration: progress.totalDuration))
                Text(string(forTime: progress.completionTime))
            }
        }
    }
}

// hidden while nothing is queued; ∞ while Play Forever is on
public struct HorizontalPlayingTimeRemainingView: View {
    var trackFetcher: TrackFetcher
    var progress: PlaybackProgress

    public init(trackFetcher: TrackFetcher) {
        self.trackFetcher = trackFetcher
        self.progress = trackFetcher.progress
    }

    public var body: some View {
        if trackFetcher.playForever == true {
            Text("\u{221E}")
                .font(.title)
                .accessibilityLabel("Playing forever, no finish time")
        } else if progress.totalDuration > 0 {
            HStack {
                Text(format(duration: progress.totalDuration))
                Text(string(forTime: progress.completionTime))
            }
        }
    }
}


// Move to iPhone / iPad / Server
struct MoveQueueButton: View {
    var trackFetcher: TrackFetcher
    @ObservedObject private var playback = AppPlayback.shared

    var body: some View {
        QueueTransferButton(control: playback.queueTransfers, trackFetcher: trackFetcher,
                            isCarPlayConnected: playback.isCarPlayConnected)
    }
}

// used on the iPad
public struct BigButtonView: View {
    var trackFetcher: TrackFetcher
    let onScan: () -> Void
    let onGoOffline: () -> Void
    @Environment(\.motion) private var motion

    public init(trackFetcher: TrackFetcher,
                onScan: @escaping () -> Void,
                onGoOffline: @escaping () -> Void)
    {
        self.trackFetcher = trackFetcher
        self.onScan = onScan
        self.onGoOffline = onGoOffline
    }

    public var body: some View {
        let localPlayToggle = Binding<Bool>(get: { self.trackFetcher.queueType == .local },
                                            set: { self.trackFetcher.selectQueue($0 ? .local : .remote) })

        return
          VStack(alignment: .leading) {
              HStack {
                  SkipCurrentTrackButton(trackFetcher: self.trackFetcher)

                  PlayPauseButton(trackFetcher: self.trackFetcher)

                  VerticalPlayingTimeRemainingView(trackFetcher: trackFetcher)

                  PlayRandomTrackButton(trackFetcher: trackFetcher)
                  PlayNewRandomTrackButton(trackFetcher: trackFetcher)
                  ShuffleQueueButton(trackFetcher: trackFetcher)
                  // grouped to stay within SwiftUI's 10-view ViewBuilder limit
                  Group {
                      PlayUntilButton(trackFetcher: trackFetcher)
                      PlayForButton(trackFetcher: trackFetcher)
                      TrackVolumeButton(trackFetcher: trackFetcher)
                      PlayForeverToggle(trackFetcher: trackFetcher)
                  }
                  Button(action: {
                       self.trackFetcher.cacheQueue()
                   }) {
                      Text("Cache Q")
                        .underline().foregroundStyle(DJTheme.neonCyan)
                  }
                  ClearQueueButton(trackFetcher: trackFetcher)
              }
              .timeRemainingMotion(trackFetcher)
              HStack {
                  /*
                   Button(action: {
                   self.trackFetcher.clearCache()
                   }) {
                   Text("Clear Cache")
                   .underline().foregroundColor(Color.red)
                   }
                   */
                  OfflineScanButton(trackFetcher: trackFetcher, onScan: onScan, onGoOffline: onGoOffline)

                  MasterVolumeControl(trackFetcher: trackFetcher)

                  MoveQueueButton(trackFetcher: trackFetcher)

                  Group {
                      if !trackFetcher.useLocalContentOnly {
                          VStack {
                              HStack {
                                  Text("Play Local:")
                                  Toggle("", isOn: localPlayToggle).labelsHidden()
                              }
                          }
                      }

                      RefreshTracksFromServerButton(trackFetcher: trackFetcher)
                      RefreshQueueButton(trackFetcher: trackFetcher)

                      Spacer()
                  }
              }
              // fades Play Local and lets its neighbours slide
              .animation(motion.normal, value: trackFetcher.useLocalContentOnly)
          }
    }
}

public struct SmallButtonView: View {
    var trackFetcher: TrackFetcher
    let onScan: () -> Void
    let onGoOffline: () -> Void
    @State private var showingActionSheet = false
    @State private var confirmingClearCache = false
    @State private var showingPlayUntilPicker = false
    @State private var showingPlayForPicker = false
    @State private var showingVolumePicker = false
    @State private var playUntilTime = Date()
    @State private var playForHours = 1
    @State private var playForMinutes = 0
    @Environment(\.motion) private var motion

    public init(trackFetcher: TrackFetcher,
                onScan: @escaping () -> Void,
                onGoOffline: @escaping () -> Void)
    {
        self.trackFetcher = trackFetcher
        self.onScan = onScan
        self.onGoOffline = onGoOffline
    }

  public var body: some View {
        let localPlayToggle = Binding<Bool>(get: { self.trackFetcher.queueType == .local },
                                            set: { self.trackFetcher.selectQueue($0 ? .local : .remote) })
        let volumeLabel = volumeGainLabel(trackFetcher.currentTrackGainDB).map { "Set Volume…  (\($0))" } ?? "Set Volume…"
        return VStack {

                HStack {
                    Text("Actions")
                      .underline().foregroundStyle(DJTheme.neonCyan)
                      .onTapGesture { self.showingActionSheet = true }
                      .confirmationDialog("", isPresented: $showingActionSheet, titleVisibility: .hidden) {
                          Button("Play New Random Track") { self.trackFetcher.playNewRandomTrack() }
                          Button("Play Random Track") { self.trackFetcher.playRandomTrack() }
                          Button("Play Until…") {
                              self.playUntilTime = Date().addingTimeInterval(3600)
                              self.showingPlayUntilPicker = true
                          }
                          Button("Play For…") {
                              self.playForHours = 1
                              self.playForMinutes = 0
                              self.showingPlayForPicker = true
                          }
                          if let playForever = trackFetcher.playForever {
                              Button(playForever ? "Turn Off Play Forever" : "Turn On Play Forever") {
                                  Task { await trackFetcher.setPlayForever(!playForever) }
                              }
                          }
                          Button(volumeLabel) { self.showingVolumePicker = true }
                          Button("Refresh Queue") { self.trackFetcher.refreshQueue(reportingFailure: true) }
                          Button("Refresh Tracks") { self.trackFetcher.refreshTracksForUser() }
                          Button("Cache Current Queue") { self.trackFetcher.cacheQueue() }
                          Button("Clear Cache…", role: .destructive) { self.confirmingClearCache = true }
                          Button("Clear Queue", role: .destructive) { self.trackFetcher.clearPlayingQueue() }
                          Button("Cancel", role: .cancel) { }
                      }
                    OfflineScanButton(trackFetcher: trackFetcher, onScan: onScan, onGoOffline: onGoOffline)
                }
                .sheet(isPresented: $showingPlayUntilPicker) {
                    VStack(spacing: 24) {
                        Text("Play Until").font(.headline)
                        DatePicker("", selection: $playUntilTime, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                            .labelsHidden()
                            .datePickerStyle(.wheel)
                        HStack {
                            Button("Cancel") { showingPlayUntilPicker = false }
                            Spacer()
                            Button("Confirm") {
                                trackFetcher.playUntil(date: playUntilTime)
                                showingPlayUntilPicker = false
                            }
                            .bold()
                        }
                    }
                    .padding()
                }

                HStack {
                    SkipCurrentTrackButton(trackFetcher: self.trackFetcher)

                    PlayPauseButton(trackFetcher: self.trackFetcher)

                    if !trackFetcher.useLocalContentOnly {
                        VStack {
                            HStack {
                                Text("Play Local:")
                                Toggle("", isOn: localPlayToggle).labelsHidden()
                            }
                        }
                    }
                }
                // fades Play Local and lets its neighbours slide
                .animation(motion.normal, value: trackFetcher.useLocalContentOnly)

                MasterVolumeControl(trackFetcher: trackFetcher)

                MoveQueueButton(trackFetcher: trackFetcher)

                HStack {
                    Spacer()
                    HorizontalPlayingTimeRemainingView(trackFetcher: trackFetcher)
                }
                .timeRemainingMotion(trackFetcher)
        }
        .confirmationDialog("Delete all downloaded tracks from this device?",
                            isPresented: $confirmingClearCache,
                            titleVisibility: .visible) {
            Button("Delete Downloads", role: .destructive) { self.trackFetcher.clearCache() }
            Button("Cancel", role: .cancel) { }
        }
        .sheet(isPresented: $showingPlayForPicker) {
            VStack(spacing: 24) {
                Text("Play For").font(.headline)
                HStack(spacing: 0) {
                    Picker("Hours", selection: $playForHours) {
                        ForEach(0...23, id: \.self) { h in Text("\(h)h").tag(h) }
                    }
                    .pickerStyle(.wheel)
                    .frame(width: 100)
                    Picker("Minutes", selection: $playForMinutes) {
                        ForEach(0...59, id: \.self) { m in Text("\(m)m").tag(m) }
                    }
                    .pickerStyle(.wheel)
                    .frame(width: 100)
                }
                HStack {
                    Button("Cancel") { showingPlayForPicker = false }
                    Spacer()
                    Button("Confirm") {
                        let duration = TimeInterval(playForHours * 3600 + playForMinutes * 60)
                        trackFetcher.playUntil(date: Date().addingTimeInterval(duration))
                        showingPlayForPicker = false
                    }
                    .bold()
                }
            }
            .padding()
        }
        .sheet(isPresented: $showingVolumePicker) {
            TrackVolumeSheet(trackFetcher: trackFetcher, isPresented: $showingVolumePicker)
        }
    }
}

public struct PlayingTracksView: View {
    var trackFetcher: TrackFetcher
    let server: ServerType
    let onScan: () -> Void
    let onGoOffline: () -> Void

    public init(_ client: Client,
                onScan: @escaping () -> Void,
                onGoOffline: @escaping () -> Void)
    {
        self.trackFetcher = client.trackFetcher
        self.server = client.serverConnection
        self.onScan = onScan
        self.onGoOffline = onGoOffline
    }

    public var body: some View {

        VStack(alignment: .leading) {
            if layoutIsLarge() {
                BigButtonView(trackFetcher: trackFetcher, onScan: onScan, onGoOffline: onGoOffline)
            } else {
                SmallButtonView(trackFetcher: trackFetcher, onScan: onScan, onGoOffline: onGoOffline)
            }
            PlayingTrackView(trackFetcher: trackFetcher)
            PlayingQueueView(trackFetcher: trackFetcher)
            VersionLabel(server: trackFetcher.useLocalContentOnly ? nil : server)
                .frame(maxWidth: .infinity)
        }
        .playbackProblemMotion(trackFetcher)
    }
}



