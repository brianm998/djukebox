import Foundation
import Testing
import DJukeboxLiveActivityShared
@testable import DJukeboxClient

@MainActor
struct LiveActivityMappingTests {
    let now = Date(timeIntervalSince1970: 1_000_000)

    @Test func nothingPlaying() {
        let s = LiveActivityMapping.contentState(
            title: nil, artist: nil, album: nil, isPaused: true,
            position: nil, duration: nil, mode: .server, availability: .available, now: now)
        #expect(!s.hasTrack && !s.isPlaying)
        #expect(s.trackStart == nil && s.trackEnd == nil)
        #expect(s.mode == .server && s.server == .available)
    }

    @Test func playingRemote() {
        let s = LiveActivityMapping.contentState(
            title: "T", artist: "A", album: "B", isPaused: false,
            position: 30, duration: 200, mode: .server, availability: .available, now: now)
        #expect(s.isPlaying && s.hasTrack)
        #expect(s.trackStart == now.addingTimeInterval(-30))
        #expect(s.trackEnd == now.addingTimeInterval(170))
    }

    @Test func pausedLocal() {
        let s = LiveActivityMapping.contentState(
            title: "T", artist: "A", album: nil, isPaused: true,
            position: 30, duration: 200, mode: .local, availability: .available, now: now)
        #expect(s.hasTrack && !s.isPlaying)
        #expect(s.trackStart == nil && s.trackEnd == nil)
        #expect(s.mode == .local)
    }

    @Test func nonFiniteGivesNoInterval() {
        let a = LiveActivityMapping.contentState(
            title: "T", artist: "A", album: nil, isPaused: false,
            position: .nan, duration: 200, mode: .local, availability: .available, now: now)
        let b = LiveActivityMapping.contentState(
            title: "T", artist: "A", album: nil, isPaused: false,
            position: 3, duration: .infinity, mode: .local, availability: .available, now: now)
        #expect(a.trackStart == nil && a.trackEnd == nil && a.isPlaying)
        #expect(b.trackStart == nil && b.trackEnd == nil)
    }

    @Test func serverUnavailable() {
        let s = LiveActivityMapping.contentState(
            title: nil, artist: nil, album: nil, isPaused: true,
            position: nil, duration: nil, mode: .local, availability: .unavailable, now: now)
        #expect(s.mode == .local && s.server == .unavailable)
    }

    @Test func updateOnlyOnRealChange() {
        let a = LiveActivityMapping.contentState(
            title: "T", artist: "A", album: nil, isPaused: false,
            position: 30, duration: 200, mode: .server, availability: .available, now: now)
        let drift = LiveActivityMapping.contentState(
            title: "T", artist: "A", album: nil, isPaused: false,
            position: 31, duration: 200, mode: .server, availability: .available,
            now: now.addingTimeInterval(1.2))
        let paused = LiveActivityMapping.contentState(
            title: "T", artist: "A", album: nil, isPaused: true,
            position: 31, duration: 200, mode: .server, availability: .available, now: now)
        #expect(LiveActivityMapping.shouldUpdate(from: nil, to: a))
        #expect(!LiveActivityMapping.shouldUpdate(from: a, to: a))
        #expect(!LiveActivityMapping.shouldUpdate(from: a, to: drift))
        #expect(LiveActivityMapping.shouldUpdate(from: a, to: paused))
    }

    private func withNext(paused: Bool = false, mode: PlaybackMode = .server,
                          nextDuration: TimeInterval?) -> DJukeboxActivityContentState {
        LiveActivityMapping.contentState(
            title: "T", artist: "A", album: "B", isPaused: paused,
            position: 30, duration: 200, mode: mode, availability: .available,
            nextTitle: "N", nextArtist: "NA", nextAlbum: "NB", nextDuration: nextDuration, now: now)
    }

    @Test func nextFilledOnlyWhenPlayingServerWithDuration() {
        let s = withNext(nextDuration: 180)
        #expect(s.next == DJukeboxActivityNextTrack(
            title: "N", artist: "NA", album: "NB", duration: 180))
        #expect(withNext(paused: true, nextDuration: 180).next == nil)
        #expect(withNext(mode: .local, nextDuration: 180).next == nil)
        #expect(withNext(nextDuration: 0).next == nil)
        #expect(withNext(nextDuration: .infinity).next == nil)
        #expect(withNext(nextDuration: .nan).next == nil)
        #expect(withNext(nextDuration: nil).next == nil)
    }

    @Test func shouldUpdateWhenOnlyNextChanges() {
        let a = withNext(nextDuration: 180)
        let b = withNext(nextDuration: 181)
        #expect(LiveActivityMapping.shouldUpdate(from: a, to: b))
        #expect(LiveActivityMapping.shouldUpdate(from: withNext(nextDuration: nil), to: a))
    }
}
