# 3943: Play For and Play Until switch Play Forever off

## Decision

Play For and Play Until name a stopping time, and Play Forever would play past
it. So `TrackFetcher.playUntil(date:)`, for a future date with Play Forever on,
switches it off on the viewed queue and then fills the queue. The other queue's
setting is left alone.

- If switching off fails, the failure is shown and the queue is not filled.
- If the fill then fails, the failure is shown and Play Forever stays off.

The rule is not in the players' `playUntil` or the server's `/playuntil` route:
the lock screen's Play uses them to fill an hour when the queue is empty, which
is not a request to stop.
