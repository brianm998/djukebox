# 3769: the agent `tests` check runs the test step's suites

## Decision

The four suites of the test step have `level = "fast"`, and `[binding.fast]`
binds it to `development` and `test_step`. An agent's `run_check tests` now runs
those suites, chosen by `[impact]`, so a client change runs
`swift test --package-path DJukeboxClient`.

`[suite.swift-client]` builds the macOS and iOS apps **before** `swift test`, and
has a `rerun` command that runs only the named tests.

## Why

With no development binding MASON runs the `test` command in the machine's
project file instead of the suites. That command only built DJukeboxClient, so
the check was green on a test target that did not compile. A suite key such as
`build` does not reach that path.

A `rerun` command also reruns failed tests in the test step, and a pass there
counts the suite as flaky but green. With the app builds after the tests, a
failed test would have skipped them and that green would not cover them.

## Trade-offs

- A client check is slower: it also builds both apps, as the test step does.
- A change to DJukeboxCommon runs all three Swift suites in the check.
- A test failure is reported only once both apps build.
