# 3927: moving the server's queue to the phone

- The current song is downloaded and loaded while the server plays on; the take
  comes last. Each of the two waits at most 5 s, then the song is streamed.
- A 409 means the song changed: prepare the new one. After three changes, take
  whatever is playing.
- A phone queue is replaced only after confirmation, also if songs were queued
  there while the move was being prepared.
- A take with no reply is sent 3 times with one `transferId`. The id is then
  kept for 10 minutes, so the next tap recovers the queue without going by the
  server's (now empty) one.
- If the client is replaced while the take is out, the queue is given back to
  the server with `/queue/replace`.
- Known limit: the kept id is in memory only, so quitting or reconnecting loses it.
