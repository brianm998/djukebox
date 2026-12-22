import Testing
@testable import DJukeboxCommon

struct NewRandomPickTests {
    @Test func theOnlyUnheardTrackInTenThousandIsAlwaysFound() {
        let tracks = Array(0..<10_000)
        for _ in 0..<50 {
            let picked = NewRandomPick.pick(from: tracks,
                                            lastHeard: { $0 == 4321 ? nil : Double($0) },
                                            isUsable: { _ in true })
            #expect(picked == 4321)
        }
    }

    @Test func withEverythingHeardPicksFromTheLeastRecentlyHeard() {
        // the higher the number, the longer ago it was heard
        let tracks = Array(0..<1000)
        for _ in 0..<50 {
            let picked = NewRandomPick.pick(from: tracks,
                                            lastHeard: { Double(-$0) },
                                            isUsable: { _ in true })
            #expect((990..<1000).contains(picked ?? -1))
        }
    }

    @Test func unusableTracksArePassedOver() {
        let times: [Int: Double] = [1: 10, 2: 20, 3: 30]
        let picked = NewRandomPick.pick(from: [0, 3, 2, 1],
                                        lastHeard: { times[$0] },
                                        isUsable: { $0 > 1 })
        #expect(picked == 2)
    }

    @Test func nothingUsableIsNil() {
        let picked = NewRandomPick.pick(from: [1, 2],
                                        lastHeard: { $0 == 1 ? 5 : nil },
                                        isUsable: { _ in false })
        #expect(picked == nil)
    }
}
