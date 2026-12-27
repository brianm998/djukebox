# 3916: how the phone starts a handed-over queue

- Nothing of the first track is heard before the position: `play()` waits for a
  zero-tolerance seek. If that seek fails, a tolerant one is made and the track
  plays from wherever it lands, rather than staying silent.
- A first track with no playable URL right now is held at its position, as the
  current track is after a media services reset, and not passed over (3766 keeps
  it queued either way): passing over it would lose the position. With Play
  Forever on, downloads play meanwhile instead, as in 3904.
