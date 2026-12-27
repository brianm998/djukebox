# 3941: when a moved queue goes offline, and what a lost server does

- Only a move to the phone goes offline by itself; Play Local never does. It
  happens when every moved song still queued is downloaded, or the network path
  has neither WiFi nor Ethernet (a VPN over cellular counts as away).
- Going back online ends this until the next move.
- The count on the queue view counts queue entries: a song queued twice counts
  twice.
- A stream still playing what it has buffered is left until it stops.
- A paused stream with no file is kept until the user presses play, so it can
  still use what it buffered. A stream that *fails* while paused gives way to
  the next song at once, still paused.
- With nothing else able to play, the song is held and starts, at its position,
  once a download arrives, if it was playing.
