# 3894: tracks without a sidecar (task 4203)

- The hash is the SHA-1 of the whole file, as the sidecars had it, so history
  still matches. Editing a file's tags therefore makes it a new track.
- A sidecar beats tags. A file read directly also never replaces the metadata of
  a track that another available file already has.
- `Artist` is the album artist tag, else the artist tag; `Credit` is the artist
  tag. A missing tag is filled from `Artist=Album=Track=Title.ext`,
  `Artist=Title.ext`, then `Artist/Album/Title.ext`, with `_` read as a space.
- Tags are read with AVFoundation: AudioToolbox does not give the album artist.
- A file that opens but does not play is skipped. One that cannot be read is a
  disk error, so nothing is flagged as missing.
