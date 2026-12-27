# 3864: retrying a failed audio engine start

Adds to [3414](3414-engine-restart-and-position.md).

- A failed start is retried after 0.25, 0.5, 1, 2 and 4 seconds. Meanwhile the
  track stays current at its position, including a new track that has not
  played yet.
- When the retries run out the outcome is as in 3414: a track that was playing
  is paused; a new track goes back to the head of the queue.
- Pause, skip and a new output change cancel or replace a pending retry.
  Clearing the queue drops a new track that is still being retried, but does not
  stop the retries for a track that was already playing.
- An engine found stopped with no notification is handled like an output change.
- The output device is not pinned: the player follows the system default.
