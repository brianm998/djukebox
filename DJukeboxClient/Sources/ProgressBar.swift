import SwiftUI

// What the bar shows, and what it is showing it for.
struct ProgressReading: Equatable {
    var song: String?     // nil while nothing is playing
    var queue: UUID?      // TrackFetcher.queueSource; nil until a queue has arrived
    var level: Double
    var max: Double

    // how much of the bar is filled, 0...1; empty without a duration
    var fraction: Double {
        let fraction = level / max
        guard max > 0, fraction.isFinite else { return 0 }
        return Swift.min(Swift.max(fraction, 0), 1)
    }

    // Positions arrive about every 0.5 s from the server's queue (StreamSession
    // sends one every 10th tick of 50 ms) and every 1 s from the local player
    // (Client.refreshTask reads its queue). A step longer than this, with room
    // for a late update, is a seek.
    static let longestStep: TimeInterval = 2

    // How many seconds the bar takes to move from `old` to `new`, or nil to move
    // at once. A step forward in the same song is the time between the two
    // updates, so it moves over that long and arrives as the next one does.
    static func travelTime(from old: ProgressReading?, to new: ProgressReading) -> TimeInterval? {
        guard let old,
              new.song != nil, old.song == new.song,
              new.queue != nil, old.queue == new.queue,
              new.max > 0, old.max == new.max
        else { return nil }
        let step = new.level - old.level
        return step > 0 && step <= longestStep ? step : nil
    }
}

public struct ProgressBar: View {
    public struct State {
        public init(level: Double = 0, max: Double = 1) {
            self.level = level
            self.max = max
        }
        var level: Double // 0..max
        var max: Double
    }

    public init(state: ProgressBar.State, song: String?, queue: UUID?,
                labelClosure: ((Double) -> String)?)
    {
        self.state = state
        self.song = song
        self.queue = queue
        self.labelClosure = labelClosure
    }
    
    public var state: ProgressBar.State
    var song: String?
    var queue: UUID?
    var labelClosure: ((Double) -> String)?
    @Environment(\.motion) private var motion
    @SwiftUI.State private var previous: ProgressReading?

    public var body: some View {
        let reading = ProgressReading(song: song, queue: queue, level: state.level, max: state.max)
        let travel = ProgressReading.travelTime(from: previous, to: reading)
        return GeometryReader { geometry in
            ZStack(alignment: .trailing) {
                ZStack(alignment: .leading) {
                    Rectangle().frame(width: geometry.size.width,
                                      height: geometry.size.height)
                      .opacity(0.25)
                      .foregroundStyle(DJTheme.textSecondary)

                    Rectangle().frame(width: CGFloat(reading.fraction)*geometry.size.width,
                                      height: geometry.size.height)
                      .foregroundStyle(DJTheme.neonGradientHorizontal)
                      .animation(travel.flatMap(motion.steady), value: reading)

                }
                if self.labelClosure != nil && self.state.level > 0 {
                    Text(self.labelClosure!(self.state.max-self.state.level))
                      .offset(x: -8)
                      .foregroundStyle(DJTheme.textPrimary)
                      .opacity(0.85)
                }
            }
//            .cornerRadius(6)
        }
        .onChange(of: reading, initial: true) { _, shown in previous = shown }
    }
}

