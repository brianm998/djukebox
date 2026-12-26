# 3757: when the track-change background task ends

## Decision

The task opened when a track finishes stays open until the first of:

- the next item is playing;
- the player is paused, which includes a track being held;
- nothing is loaded: the queue is empty, was cleared, or the last item failed;
- the system expires it.

A bad file that is replaced by the next queued track does not end it: the wait
is then for the replacement.

## Limit

A stream held while the server is unreachable ends the task, so iOS may suspend
the app before the automatic retry.
