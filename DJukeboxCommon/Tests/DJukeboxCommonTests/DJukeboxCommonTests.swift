import Testing
@testable import DJukeboxCommon

// `<=` on Log.Level compares severity: `.error` is the most severe and is
// shown by a handler set at any threshold; `.debug` is the least severe.
@Test func levelSeverityOrdering() {
    #expect(Log.Level.error <= Log.Level.debug)
    #expect(Log.Level.warn <= Log.Level.info)
    #expect(!(Log.Level.debug <= Log.Level.error))
}

@Test func stringLogData() {
    let data = StringLogData(with: "hello")
    #expect(data.description == "hello")
}

@Test func consoleLogLevel() {
    func level(_ value: String?, test: Bool) -> Log.Level? {
        Log.consoleLevel(environment: value.map { [Log.levelVariable: $0] } ?? [:],
                         isTestRun: test)
    }
    #expect(level(nil, test: true) == nil)
    #expect(level(nil, test: false) == .debug)
    #expect(level("DEBUG", test: true) == .debug)
    #expect(level("warn", test: false) == .warn)
    #expect(level("off", test: false) == nil)
    #expect(level("loud", test: false) == .debug)
}

@Test func thisProcessIsATestRun() {
    #expect(Log.isTestRun())
    #expect(!Log.isTestRun(environment: [:], processName: "Run"))
    #expect(Log.isTestRun(environment: [:], processName: "xctest"))
}
