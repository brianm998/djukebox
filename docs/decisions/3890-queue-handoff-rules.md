# 3890: rules for handing a queue between players

- A move is neither a play nor a skip: it writes no history. Whoever finishes
  the song records it.
- A replace must name what it discards. It is accepted if the player holds that
  list or a suffix of it (songs may have finished meanwhile), ignoring hashes
  with no metadata, which clients never see. Otherwise `queueChanged`.
- A replace that fails changes nothing and leaves no retry behind. So, unlike a
  track the queue starts itself, a handoff whose engine will not start is not
  retried: the caller still has the queue.
- A position at or past the end starts the next track at 0; a negative or
  non-finite one counts as 0.
