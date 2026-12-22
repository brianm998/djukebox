import Foundation

// The master level as last known on this device, and whether the server still
// has to be told about it.
struct MasterGainStore {
    let defaults: UserDefaults
    private let levelKey = "masterGainDB"
    private let pendingKey = "masterGainPending"

    var level: Double? { defaults.object(forKey: levelKey) as? Double }
    var isPending: Bool { defaults.bool(forKey: pendingKey) }

    func save(level: Double, pending: Bool) {
        defaults.set(level, forKey: levelKey)
        defaults.set(pending, forKey: pendingKey)
    }
}
