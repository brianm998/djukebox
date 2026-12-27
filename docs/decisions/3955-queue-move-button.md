# 3955: When the queue move button shows

- "Move to iPhone/iPad" shows while the server's queue is shown and not empty.
  It also shows on an empty one for 10 minutes after a take whose reply was
  lost, since pressing it again is how that queue is recovered.
- "Move to Server" shows while the phone's queue is shown and not empty. It is
  disabled while CarPlay is connected, and CarPlay connecting cancels a move to
  the server that hasn't been sent, because CarPlay plays the phone's queue.
- While a move runs its button stays, whichever queue is shown.
