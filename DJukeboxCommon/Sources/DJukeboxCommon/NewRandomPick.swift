/// The "New Random" rule, shared by the server and the clients' local queue.
public enum NewRandomPick {
    /// A random usable candidate that has never been heard. When there is none,
    /// a random one of those heard longest ago: the oldest 1% of the heard
    /// candidates (at least one), so repeated presses still vary.
    ///
    /// `lastHeard` is the time of the latest play or skip, nil if there is none.
    /// `isUsable` (not already queued, playable) may be costly, so it is only
    /// asked until enough candidates have been found.
    public static func pick<Candidate>(from candidates: [Candidate],
                                       lastHeard: (Candidate) -> Double?,
                                       isUsable: (Candidate) -> Bool) -> Candidate? {
        var unheard: [Candidate] = []
        var heard: [(candidate: Candidate, time: Double)] = []
        for candidate in candidates {
            if let time = lastHeard(candidate) {
                heard.append((candidate, time))
            } else {
                unheard.append(candidate)
            }
        }
        if let found = unheard.shuffled().first(where: isUsable) {
            return found
        }

        let poolSize = max(1, heard.count / 100)
        var pool: [Candidate] = []
        for (candidate, _) in heard.sorted(by: { $0.time < $1.time }) where isUsable(candidate) {
            pool.append(candidate)
            if pool.count == poolSize { break }
        }
        return pool.randomElement()
    }
}
