# 3414: restarting the audio engine, and where the position comes from

- A stopped engine can't say where playback was, so the player also keeps a
  wall-clock position (`SuspendingClock`). A restart after an output change is
  therefore approximate. Which clock readers get is now decided by
  [3764](3764-mac-player-position-clock.md).
- If a restart fails in the middle of a track, the track stays current and
  paused at its position, not back in the pending queue, which would lose the
  position. If a new track can't start, it goes back to the head of the queue.
- A completion callback is ignored while the engine is stopped, so an output
  change is never counted as the end of a track.
