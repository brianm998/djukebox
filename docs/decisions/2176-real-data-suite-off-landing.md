# 2176: A slow real-data suite runs on a schedule, not in the test step

Task: #2369.

## Context

Every suite runs against fakes: zero-byte `.mp3` files and `FakeAudioPlayer`. No
test decodes real audio, reads a real duration, or runs the server and client
together. The playback bugs of #1293-#1297, #2274 and #2276 were found by using
the app.

## Decision

1. `scripts/test-real-data.sh` makes spoken m4a fixtures in a temp directory,
   starts the real server on a free localhost port with its paths in that
   directory, and runs the swift-testing package `RealData/` against it.
2. `[suite.swift-real-data]` exists in `.mason/mason.toml` (regex parser) but is
   in no step's `suites` and not in `.mason/landing.toml`. `[impact]` maps
   `RealData/**` and the script to no suites, so editing them costs the test
   step nothing.
3. A nightly schedule in the machine's project registration runs it.
4. `MacAudioPlayer` now moves on to the next queued track when a file cannot be
   opened. Before, the bad track was dropped but the queue sat until something
   else called `play`; the suite's corrupt-file test showed it.
