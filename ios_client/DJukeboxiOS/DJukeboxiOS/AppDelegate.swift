//
//  AppDelegate.swift
//  DJukeboxiOS
//
//  Created by Brian Martin on 5/7/20.
//  Copyright © 2020 Brian Martin. All rights reserved.
//

import UIKit
import Intents
import AVFoundation
import DJukeboxCommon
import DJukeboxClient

// The app's entry point is now DJukeboxApp (SwiftUI App lifecycle). This
// AppDelegate survives only as an @UIApplicationDelegateAdaptor target (see
// DJukeboxApp.swift) for the two pieces of real UIKit setup that don't have a
// SwiftUI-native equivalent: the audio session category/mode and the
// UINavigationBar appearance theming.
class AppDelegate: UIResponder, UIApplicationDelegate {

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {

#if DEBUG
        Log.handlers =
          [
            .console: ConsoleLogHandler(at: .debug),
            .file   : FileLogHandler(at: .debug),
            .alert  : AlertLogHandler(at: .error),
          ]
#else
        Log.handlers =
          [
            .console: ConsoleLogHandler(at: .warn),
          ]
#endif

        Log.i("Application Starting")
        startPlaybackLog()

        // make sure that the app can play audio in the background
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(AVAudioSession.Category.playback,
                                    mode: AVAudioSession.Mode.default,
                                    options: [])
        } catch let error as NSError {
            Log.e("Failed to set the audio session category and mode: \(error.localizedDescription)")
        }

        configureBarAppearance()

        // Registers the live-activity action handler and starts the connection,
        // so a lock-screen tap that launches the app in the background works.
        MainActor.assumeIsolated {
            AppPlayback.shared.ensureStarted()
        }

        return true
    }

    // Kept in release builds too, and shareable from the version line. The
    // SwiftUI lifecycle doesn't call the delegate's foreground/background
    // methods, so those come from the notifications.
    private func startPlaybackLog() {
        let log = PlaybackLog.shared
        log.enable()
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        log.record("app launched, version \(build ?? "unknown")")
        for (name, event) in [(UIApplication.didEnterBackgroundNotification, "app background"),
                              (UIApplication.willEnterForegroundNotification, "app foreground")]
        {
            // never removed: the delegate lives as long as the process
            _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                log.record(event)
            }
        }
    }

    // In-app handling of "Play <artist> on DJukebox" (INPlayMediaIntent).
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        intent is INPlayMediaIntent ? SiriMediaHandler() : nil
    }

    // Theme the navigation bars for the dark neon look: a dark translucent
    // background (so the screen gradient shows through) with bright titles and a
    // cyan tint for bar buttons.
    //
    // NOTE: we deliberately do NOT customize UITabBar.appearance() here. On
    // iPadOS 26 setting the tab bar's standard/scrollEdge appearance makes the
    // system render a *second* tab bar at the top of the window. The selected-tab
    // color already comes from the root `.tint(DJTheme.accent)`, so the tab bar
    // stays correctly themed without an appearance override.
    private func configureBarAppearance() {
        let cyan   = UIColor(red: 0x12/255.0, green: 0xDB/255.0, blue: 0xFF/255.0, alpha: 1)
        let bright = UIColor(red: 0xF3/255.0, green: 0xE9/255.0, blue: 0xFF/255.0, alpha: 1)
        let barTint = UIColor(red: 0x0B/255.0, green: 0x06/255.0, blue: 0x20/255.0, alpha: 0.55)

        let nav = UINavigationBarAppearance()
        nav.configureWithTransparentBackground()
        nav.backgroundColor = barTint
        nav.titleTextAttributes = [.foregroundColor: bright]
        nav.largeTitleTextAttributes = [.foregroundColor: bright]
        UINavigationBar.appearance().standardAppearance = nav
        UINavigationBar.appearance().scrollEdgeAppearance = nav
        UINavigationBar.appearance().compactAppearance = nav
        UINavigationBar.appearance().tintColor = cyan
    }
}

// Handles Siri play requests by queueing the matching downloaded tracks.
final class SiriMediaHandler: NSObject, INPlayMediaIntentHandling {

    @MainActor
    static func requestAuthorizationIfNeeded() {
        guard INPreferences.siriAuthorizationStatus() == .notDetermined else { return }
        // @Sendable: Siri may call back off the main thread, where a closure
        // inheriting this method's main-actor isolation would trap.
        INPreferences.requestSiriAuthorization { @Sendable _ in }
    }

    func handle(intent: INPlayMediaIntent, completion: @escaping (INPlayMediaIntentResponse) -> Void) {
        let search = intent.mediaSearch
        let request = MediaRequest(artist: search?.artistName,
                                   album: search?.albumName,
                                   title: search?.mediaName.flatMap { search?.mediaType == .song ? $0 : nil },
                                   name: search?.mediaType == .song ? nil : search?.mediaName)
        // The completion handler isn't Sendable; box it so the main-actor task
        // can call it without a region-isolation error.
        let reply = SiriReply(completion)
        Task { @MainActor in
            guard let client = await AppPlayback.shared.connectedClient(timeout: 20),
                  let player = client.trackFetcher.audioPlayer.player else {
                reply.send(.failure)
                return
            }
            let downloaded = client.trackFetcher.downloadedTracks
            switch MediaRequestMatcher.match(request, in: downloaded) {
            case .matched(let tracks):
                do {
                    _ = try await player.playTracks(tracks)
                    reply.send(.success)
                } catch {
                    Log.e("Siri play failed: \(error)")
                    reply.send(.failure)
                }
            case .noMatch, .ambiguous:
                reply.send(.failure)
            }
        }
    }
}

// Carries Siri's completion handler into a main-actor task. Siri calls it once,
// from any thread, so sending it across isolation is safe.
private final class SiriReply: @unchecked Sendable {
    private let completion: (INPlayMediaIntentResponse) -> Void

    init(_ completion: @escaping (INPlayMediaIntentResponse) -> Void) {
        self.completion = completion
    }

    func send(_ code: INPlayMediaIntentResponseCode) {
        completion(INPlayMediaIntentResponse(code: code, userActivity: nil))
    }
}
