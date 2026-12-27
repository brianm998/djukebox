# 3867: tests bound the number of stall retries, they don't fix it

- After an outside pause that the player can recover from, a test asserts 1 to
  `maxStallRetries` retries, not exactly 1.
- Timing decides the number: if the player is still `.paused` when the grace
  period ends, as can happen on a loaded CI runner, it is told to play again
  ([3863](3863-outside-pause-recovery.md)).
- Cases where the number doesn't depend on timing stay exact: none when no
  retry is allowed, all of them when the player refuses to play.
