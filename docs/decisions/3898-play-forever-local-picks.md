# 3898: how Play Forever picks on the device

- The New Random rule (`NewRandomPick`) over downloaded tracks. Streams are
  picked only when no download can be picked and the app is not offline.
- A song is picked only when the queue runs out, so queued songs play first.
- A track dropped as bad is not picked again while this player lives. Otherwise
  a never-heard bad file, which the rule prefers, would be picked until the
  failure limit held the queue.
- The setting is in `UserDefaults`, not `RuntimeState`: that isn't restored when
  the app starts on the server's queue.
