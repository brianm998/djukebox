# 3764: the Mac player's position is read from a wall clock

## Decision

`MacAudioPlayer.playingTrackPosition` reads only the lock-guarded state: the last
anchored position plus the wall-clock time since, capped at the duration. Only the
audio queue asks the player node, when it stops the clock (pause and output
change).

## Why

The getter is called from request and stream threads, while the audio queue stops
and reconnects the node.

## Limit

While playing, the position leaves out output latency and any stall in rendering.
The next pause corrects it from the node. After an output change the engine has
already stopped, so that restart uses the clock.
