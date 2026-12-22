import Foundation
import Combine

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

// Follows the browser's client for as long as the returned subscription is held:
// the current one (if any), however late it connects, then each one that
// replaces it (a scan, or the lock screen's Server button). Each is switched to
// play on the phone before `attach` gets it.
@MainActor
public func followClientsForCarPlay(of browser: ServerBrowser,
                                    attach: @escaping @MainActor (Client) -> Void) -> AnyCancellable {
    browser.$state
        .compactMap { [weak browser] state -> Client? in
            if case .connected(let client) = state { return client }
            // mid-scan the previous client is still the one playing
            return browser?.currentClient
        }
        .removeDuplicates { $0 === $1 }
        .sink { client in
            carPlayDidConnect(client.trackFetcher)
            attach(client)
        }
}
