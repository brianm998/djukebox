# 3829: the console log is off in test runs

`DJUKEBOX_LOG_LEVEL` (`debug`, `info`, `warn`, `error`, `off`) sets the default
console level. Unset or unrecognised, it is `debug`, except in a test run, where
the console log is off so that failures can be seen.

A test run is one with `XCTestConfigurationFilePath` set (Xcode), or a process
named `xctest`, `*.xctest` or `swiftpm-testing-helper` (`swift test`).

The server (`Run`) never counts as a test run, even when a test starts it. The
apps set their own handlers and ignore the variable.
