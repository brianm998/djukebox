import Foundation
import Testing
@testable import DJukeboxClient

struct ProgressBarMotionTests {
    private let queue = UUID()

    private func reading(_ level: Double, song: String? = "a", max: Double = 200) -> ProgressReading {
        ProgressReading(song: song, queue: queue, level: level, max: max)
    }

    private func travel(_ old: ProgressReading?, _ new: ProgressReading) -> TimeInterval? {
        ProgressReading.travelTime(from: old, to: new)
    }

    @Test func forwardTickTakesTheTimeBetweenUpdates() {
        #expect(travel(reading(10), reading(10.5)) == 0.5)   // server
        #expect(travel(reading(10), reading(11)) == 1)       // local
    }

    @Test func seeksAreImmediate() {
        #expect(travel(reading(10), reading(90)) == nil)
        #expect(travel(reading(90), reading(10)) == nil)
        #expect(travel(reading(10), reading(9.9)) == nil)
    }

    @Test func newSongOrDurationIsImmediate() {
        #expect(travel(reading(10), reading(11, song: "b")) == nil)
        #expect(travel(reading(10), reading(11, max: 300)) == nil)
    }

    @Test func firstValueIsImmediate() {
        #expect(travel(nil, reading(1)) == nil)
    }

    @Test func nothingPlayingIsImmediate() {
        let nothing = ProgressReading(song: nil, queue: queue, level: 0, max: 1)
        #expect(travel(reading(10), nothing) == nil)
        #expect(travel(nothing, reading(0.5)) == nil)
    }

    // a reconnect, or switching between the server's queue and the local one
    @Test func anotherQueueIsImmediate() {
        var other = reading(11)
        other.queue = UUID()
        #expect(travel(reading(10), other) == nil)
        other.queue = nil
        var old = reading(10)
        old.queue = nil
        #expect(travel(old, other) == nil)
    }

    @Test func noDurationDrawsAnEmptyBar() {
        #expect(reading(0, max: 0).fraction == 0)
        #expect(reading(5, max: 0).fraction == 0)
        #expect(reading(5, max: .nan).fraction == 0)
        #expect(ProgressReading(song: nil, queue: nil, level: 0, max: 1).fraction == 0)
        #expect(reading(50).fraction == 0.25)
        #expect(reading(500).fraction == 1)
    }

    @Test func motionOffOrReducedIsImmediate() {
        #expect(Motion.off.steady(1) == nil)
        #expect(Motion(enabled: true, reduced: true).steady(1) == nil)
        #expect(Motion(enabled: true, reduced: false).steady(1) != nil)
    }
}
