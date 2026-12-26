import App
import Vapor
import DJukeboxCommon
@preconcurrency import Darwin

// line-buffer stdout so logs reach a redirected file promptly
setLineBuffered()

// the server is never a test run, even when a test starts it
Log.handlers = Log.consoleHandlers(isTestRun: false)

var env = try Environment.detect()
try LoggingSystem.bootstrap(from: &env)
let app = try await Application.make(env)
do {
    try configure(app)
    try await app.execute()
} catch {
    app.logger.report(error: error)
    try? await app.asyncShutdown()
    // exit with a status rather than rethrow, which traps and leaves a crash report
    exit(1)
}
try await app.asyncShutdown()

func setLineBuffered() {
    setvbuf(stdout, nil, _IOLBF, 0)
}
