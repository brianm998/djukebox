import Foundation

// Whether Play Forever is on for this device's queue; off until switched on.
// Not part of RuntimeState, which isn't restored when the app starts on the
// server's queue.
struct PlayForeverStore {
    let defaults: UserDefaults
    private let key = "playForeverOnDevice"

    var isOn: Bool { defaults.bool(forKey: key) }

    func save(_ isOn: Bool) {
        defaults.set(isOn, forKey: key)
    }
}
