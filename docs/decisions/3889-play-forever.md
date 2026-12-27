# Play Forever

Decided by the owner (task #4188).

- An on/off switch, off by default. The server's queue and the phone's queue each
  have their own.
- A song is picked (the New Random rule) only when the queue runs out, never
  ahead, so queued songs always play first.
- Switching it on, or pressing Play, with an empty queue starts a song.
- Clear Queue leaves the switch on.
- An audio output change or a server start never starts an idle player.
- After 3 picks in a row that can't be opened, picking stops until a track starts
  or Play is pressed.
