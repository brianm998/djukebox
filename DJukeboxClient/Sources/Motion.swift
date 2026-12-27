//
//  Motion.swift
//  DJukeboxClient
//
//  The one place the clients' curves and durations come from. Views read it from
//  the environment, where it is off until an app root calls `motionEnabled()`,
//  so views hosted by tests change at once.
//

import SwiftUI

public struct Motion: Equatable, Sendable {
    public var enabled: Bool
    /// The system's Reduce Motion setting.
    public var reduced: Bool

    public static let off = Motion(enabled: false, reduced: false)

    /// The most rows that may change place at once and still glide.
    public static let moveLimit = 50

    public init(enabled: Bool, reduced: Bool) {
        self.enabled = enabled
        self.reduced = reduced
    }

    /// A state change in place.
    public var fast: Animation? { active(.easeOut(duration: 0.15)) }
    /// Something appearing or leaving.
    public var normal: Animation? { active(.easeInOut(duration: 0.25)) }
    /// Items changing place.
    public var move: Animation? { active(.snappy(duration: 0.3, extraBounce: 0)) }

    /// Following something that advances by itself, `seconds` at a time.
    public func steady(_ seconds: TimeInterval) -> Animation? { active(.linear(duration: seconds)) }

    /// `move`, unless `count` rows changing place at once are too many to follow.
    public func move(count: Int) -> Animation? {
        count > Self.moveLimit ? nil : move
    }

    /// Runs `body` inside `withAnimation`, or plainly when there is no animation.
    @MainActor
    public func run<Result>(_ animation: Animation?, _ body: () throws -> Result) rethrows -> Result {
        guard let animation else { return try body() }
        return try withAnimation(animation, body)
    }

    private func active(_ animation: Animation) -> Animation? {
        enabled && !reduced ? animation : nil
    }
}

public extension EnvironmentValues {
    @Entry var motion: Motion = .off
}

public extension View {
    /// Turns motion on below this view, following Reduce Motion. For app roots only.
    func motionEnabled() -> some View {
        modifier(MotionEnabled())
    }
}

private struct MotionEnabled: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.environment(\.motion, Motion(enabled: true, reduced: reduceMotion))
    }
}

// What a status line or section shows, as far as its animation cares: text and
// counts that change in place are left out. `source` is the queue it came from.
struct StatusMotion<Shown: Equatable>: Equatable {
    var shown: Shown
    var source: UUID? = nil

    // nil for the first value, and for one from another queue
    func animation(since previous: Self?, _ motion: Motion) -> Animation? {
        guard let previous, previous.source == source, previous.shown != shown else { return nil }
        return motion.normal
    }
}

// Goes on the view holding both the status and what is below it, so that closes
// up smoothly too.
struct StatusAnimation<Shown: Equatable>: ViewModifier {
    let current: StatusMotion<Shown>
    @Environment(\.motion) private var motion
    @State private var previous: StatusMotion<Shown>?

    func body(content: Content) -> some View {
        content
            .animation(current.animation(since: previous, motion), value: current.shown)
            .onChange(of: current, initial: true) { previous = current }
    }
}

// Fades, and takes no taps while leaving.
struct StatusFade: Transition {
    func body(content: Content, phase: TransitionPhase) -> some View {
        content
            .opacity(phase.isIdentity ? 1 : 0)
            .allowsHitTesting(phase.isIdentity)
    }
}
