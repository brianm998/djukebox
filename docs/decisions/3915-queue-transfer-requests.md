# 3915: repeating and refusing queue transfer requests

- The server remembers the last successful take and the last successful replace
  for 10 minutes, by `transferId`, in memory. A repeat gets the same answer and
  does nothing to the player. A failed request is not remembered.
- Replace leaves out unknown hashes and lists them in `dropped`; if the first is
  one of them, the next starts at 0.
- 409: the queue is not what the client confirmed. 422: no known track, or the
  first file can't be opened. 503: the audio output won't start. 400: a negative
  or non-finite position. Each leaves the server's queue unchanged.
- Never 404 for a bad request: clients read that as a server too old.
