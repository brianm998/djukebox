import SwiftUI
import Testing
@testable import DJukeboxClient

@MainActor
struct MotionTests {
    @Test func offByDefault() {
        let motion = EnvironmentValues().motion
        #expect(motion == .off)
        #expect(motion.fast == nil)
        #expect(motion.normal == nil)
        #expect(motion.move == nil)
        #expect(motion.move(count: 1) == nil)
    }

    @Test func onGivesAnimations() {
        let motion = Motion(enabled: true, reduced: false)
        #expect(motion.fast != nil)
        #expect(motion.normal != nil)
        #expect(motion.move != nil)
        #expect(motion.move(count: 1) == motion.move)
    }

    @Test func reducedGivesNone() {
        let motion = Motion(enabled: true, reduced: true)
        #expect(motion.fast == nil)
        #expect(motion.normal == nil)
        #expect(motion.move == nil)
        #expect(motion.move(count: 1) == nil)
    }

    @Test func manyRowsDoNotMove() {
        let motion = Motion(enabled: true, reduced: false)
        #expect(motion.move(count: Motion.moveLimit) != nil)
        #expect(motion.move(count: Motion.moveLimit + 1) == nil)
    }

    @Test(arguments: [Motion.off, Motion(enabled: true, reduced: false)])
    func runCallsItsClosureOnce(motion: Motion) {
        var calls = 0
        let result = motion.run(motion.normal) {
            calls += 1
            return calls
        }
        #expect(calls == 1)
        #expect(result == 1)
    }

    #if os(macOS)
    private final class Seen {
        var motion: Motion?
    }

    private struct Probe: View {
        @Environment(\.motion) private var motion
        let seen: Seen

        var body: some View {
            seen.motion = motion
            return Color.clear
        }
    }

    // Hosted offscreen: no window.
    @Test func modifierTurnsMotionOnAndFollowsReduceMotion() {
        let seen = Seen()
        let view = NSHostingView(rootView: Probe(seen: seen).motionEnabled())
        view.frame = CGRect(x: 0, y: 0, width: 10, height: 10)
        view.layoutSubtreeIfNeeded()
        #expect(seen.motion == Motion(enabled: true,
                                      reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion))
    }
    #endif
}
