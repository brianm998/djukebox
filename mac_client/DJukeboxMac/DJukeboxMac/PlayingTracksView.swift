import SwiftUI
import DJukeboxCommon
import DJukeboxClient
import UniformTypeIdentifiers

fileprivate let plainTextTypeIdentifier = UTType.plainText.identifier

// Mirrors the iOS control: in offline mode (no server) it offers to "Scan" for
// one; while connected it shows "Local", which drops back to offline (cached
// tracks only). Going offline always forces local playback.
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
                // remember the play-local choice first so a later scan can restore it
                self.onGoOffline()
                // offline mode always plays local, so force the queue too
                try? self.trackFetcher.watch(queue: .local)
                self.trackFetcher.useLocalContentOnly = true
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

public struct BigButtonView: View {
    var trackFetcher: TrackFetcher
    let onScan: () -> Void
    let onGoOffline: () -> Void

    // presented from the controls menu (a .sheet inside a macOS Menu won't fire, so
    // the state is hoisted here and the sheets hang off the bar itself)
    @State private var showingPlayUntil = false
    @State private var showingPlayFor = false
    @State private var confirmingClearCache = false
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

        // master volume sits on its own row beneath the button bar
        return VStack {
            HStack {
                Spacer()

                // mode: play-local toggle (online only, since offline forces local) + offline/scan
                VStack {
                    if !trackFetcher.useLocalContentOnly {
                        HStack {
                            Text("Play Local:")
                            Toggle("", isOn: localPlayToggle).labelsHidden()
                        }
                    }
                    OfflineScanButton(trackFetcher: trackFetcher, onScan: onScan, onGoOffline: onGoOffline)
                }

                SkipCurrentTrackButton(trackFetcher: self.trackFetcher)

                PlayPauseButton(trackFetcher: self.trackFetcher)

                VerticalPlayingTimeRemainingView(trackFetcher: trackFetcher)
                    // going offline animates this bar, but not a change of queue
                    .animation(nil, value: trackFetcher.queueSource)

                // per-track volume boost stays out of the menu (kept on the bar)
                TrackVolumeButton(trackFetcher: trackFetcher)

                // everything else collapsed into one menu — the bar had too many
                // buttons and was laying out badly
                Menu {
                    Section("Play") {
                        Button("Random") { self.trackFetcher.playRandomTrack() }
                        Button("New Random") { self.trackFetcher.playNewRandomTrack() }
                        Button("Play Until…") { self.showingPlayUntil = true }
                        Button("Play For…") { self.showingPlayFor = true }
                        PlayForeverToggle(trackFetcher: trackFetcher)
                    }
                    Section("Queue") {
                        Button("Shuffle Queue") { self.trackFetcher.shuffleQueue() }
                        Button("Clear Queue", role: .destructive) { self.trackFetcher.clearPlayingQueue() }
                        Button("Refresh Queue") { self.trackFetcher.refreshQueue(reportingFailure: true) }
                    }
                    Section("Library & Cache") {
                        Button("Refresh Tracks") { self.trackFetcher.refreshTracksForUser() }
                        Button("Cache Queue") { self.trackFetcher.cacheQueue() }
                        Button("Clear Cache…", role: .destructive) { self.confirmingClearCache = true }
                    }
                } label: {
                    Label("Controls", systemImage: "ellipsis.circle")
                }
                .fixedSize()

                Spacer()
            }
            // fades Play Local and lets its neighbours slide
            .animation(motion.normal, value: trackFetcher.useLocalContentOnly)
            .timeRemainingMotion(trackFetcher)
            .confirmationDialog("Delete all downloaded tracks from this Mac?",
                                isPresented: $confirmingClearCache) {
                Button("Delete Downloads", role: .destructive) { self.trackFetcher.clearCache() }
                Button("Cancel", role: .cancel) { }
            }
            .sheet(isPresented: $showingPlayUntil) {
                PlayUntilSheet(trackFetcher: trackFetcher, isPresented: $showingPlayUntil)
            }
            .sheet(isPresented: $showingPlayFor) {
                PlayForSheet(trackFetcher: trackFetcher, isPresented: $showingPlayFor)
            }

            MasterVolumeControl(trackFetcher: trackFetcher)
        }
        /*

         // XXX this shit doesn't work on macosx 

          .contextMenu {
              Button(action:  {
                  Log.d("one")
              }) {
                  Text("one")
              }
              Text("Fuck")
              Button(action:  {
                  Log.d("two")
              }) {
                  Text("two")
              }
          }
*/
    }
}
    
public struct PlayingTracksView: View {
    var trackFetcher: TrackFetcher
    let onScan: () -> Void
    let onGoOffline: () -> Void

    public init(_ client: Client,
                onScan: @escaping () -> Void = {},
                onGoOffline: @escaping () -> Void = {})
    {
        self.trackFetcher = client.trackFetcher
        self.onScan = onScan
        self.onGoOffline = onGoOffline
    }

    let dropDelegate = MyDropDelegate(/*imageUrls: $imageUrls, active: $active*/)

    public var body: some View {
        VStack(alignment: .leading) {
            BigButtonView(trackFetcher: trackFetcher, onScan: onScan, onGoOffline: onGoOffline)
            PlayingTrackView(trackFetcher: trackFetcher)
            PlayingQueueView(trackFetcher: trackFetcher)
              .onDrop(of: [plainTextTypeIdentifier], delegate: dropDelegate)
            
            /*
              .onDrop(of: [plainTextTypeIdentifier], isTargeted: nil) { providers in
                  for provider in providers {
                      Log.d("fuck \(provider.registeredTypeIdentifiers())")
                      if provider.hasItemConformingToTypeIdentifier(plainTextTypeIdentifier) {
                          Log.d("FUCK YES")
                          provider.loadItem(forTypeIdentifier: plainTextTypeIdentifier) { item, error in
                              Log.d("got item \(item) error \(error)")
                          }
                      } else {
                          Log.d("FUCK NO")
                      }
                      
                      provider.loadObject(ofClass: String.self) { string,two  in
                          Log.d("woot! \(string) \(two)")
                      }

                  }
                  return false
              }
*/
        }
        .playbackProblemMotion(trackFetcher)
    }
}

struct MyDropDelegate: DropDelegate {
    func validateDrop(info: DropInfo) -> Bool {
        return info.hasItemsConforming(to: [plainTextTypeIdentifier])
    }
    
    func dropEntered(info: DropInfo) {
        Log.d("dropEntered")
        //NSSound(named: "Morse")?.play()
    }
    
    func performDrop(info: DropInfo) -> Bool {
        Log.d("performDrop")
        //NSSound(named: "Submarine")?.play()
        
        //let gridPosition = getGridPosition(location: info.location)
        //self.active = gridPosition
        
        if let item = info.itemProviders(for: [plainTextTypeIdentifier]).first {
            item.loadItem(forTypeIdentifier: plainTextTypeIdentifier, options: nil) { (urlData, error) in
                //DispatchQueue.main.async {
                Log.d("UrlData \(String(describing: urlData))")
                    if let urlData = urlData as? String {
                        Log.d("FUCK: \(urlData)")
                    } else {
                        Log.d("FAILED1")
                    }
            //}
            }

            
            return true
            
        } else {
            Log.d("FAILED")
            return false
        }
    }
}


