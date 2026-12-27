import SwiftUI

public struct HistoryView: View {

    @Environment(\.motion) private var motion
    @ObservedObject var historyFetcher: HistoryFetcher
    var trackFetcher: TrackFetcher
    @State private var isScrolledToTop = true

    private static let topAnchorID = "history-top-anchor"

    public init(_ client: Client) {
        self.historyFetcher = client.historyFetcher
        self.trackFetcher = client.trackFetcher
    }

    public var body: some View {
        let animation = historyFetcher.change.animation(motion)
        VStack {
            HStack {
                Stepper(self.stepperText(), onIncrement: {
                    motion.run(motion.normal) { historyFetcher.incrementHistoryAge() }
                }, onDecrement: {
                    motion.run(motion.normal) { historyFetcher.decrementHistoryAge() }
                })
            }
            ScrollViewReader { proxy in
                List {
                    // zero-height sentinel used to detect/restore a top-of-list scroll position
                    Color.clear
                        .frame(height: 0)
                        .listRowInsets(EdgeInsets())
                        .onAppear { self.isScrolledToTop = true }
                        .onDisappear { self.isScrolledToTop = false }
                        .id(Self.topAnchorID)
                    ForEach(historyFetcher.recent) { historyEntry in
                        TrackDetail(track: historyEntry.track,
                                    trackFetcher: self.trackFetcher)
                            .transition(rowTransition)
                    }
                }
                .djListChrome()
                .animation(animation, value: historyFetcher.recent)
                .onChange(of: historyFetcher.recent) {
                    if self.isScrolledToTop {
                        motion.run(animation) {
                            proxy.scrollTo(Self.topAnchorID, anchor: .top)
                        }
                    }
                }
            }
        }
    }

    private var rowTransition: AnyTransition {
        if case .plays = historyFetcher.change {
            return .asymmetric(insertion: .move(edge: .top), removal: .opacity)
        }
        return .opacity
    }

    func stepperText() -> String {
        let age = Int(historyFetcher.recentHistoryDurationSeconds)
        let start = "History for the last"
        if age < 120 {
            return "\(start) \(age) seconds"
        } else {
            return "\(start) \(age/60) minutes"
        }
    }
    
}
