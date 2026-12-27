# 3921: the Play Forever switch in the apps

- `PlayingQueue.playForever` is nil from a server too old to have it; the apps
  then hide the switch.
- While it is on, "∞" replaces the remaining duration and finish time.
- With it on and no current track the button is Play, even if the player isn't
  paused (as after Clear Queue).
- Lock-screen Stop switches it off first: its skip would start another song. If
  that fails, or the queue can't be read, Stop also pauses.
