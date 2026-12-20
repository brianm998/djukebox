import Foundation

// When CarPlay connects, sound must come out of the phone (the car), never the
// server's house speakers, and the server is usually out of reach in a car.
// Switches the client from the server queue to the on-phone queue. It only
// changes which queue is watched: the server's queue is never changed or cleared.
// Does nothing if already local.
@MainActor
public func carPlayDidConnect(_ fetcher: TrackFetcher) {
    guard fetcher.queueType == .remote else { return }
    try? fetcher.watch(queue: .local)
}
