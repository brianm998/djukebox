# 3868: what the playback log keeps

- It is separate from `Log`: only playback events, kept in release builds, and
  meant to be shared by the user. Only the iOS app enables it.
- One file of at most about 1 MB. When a line would pass the cap, the oldest
  half is dropped.
- It never holds tokens, URLs, server addresses or device names. A track is the
  first 8 characters of its hash, an output is its port type, and an error is
  only the domain and code of it and its underlying errors. Descriptions are
  left out because they can carry the stream URL, and scrubbing them would be a
  guess about every format AVFoundation might use.
- It is in caches, so the system may delete it when storage runs short.
