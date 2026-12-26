# 3766: an unplayable queue entry stays queued

A queued track with no playable URL right now (a stream while offline) is kept:
playback passes over it, and it is saved and restored like any other. It is
removed only by the user, or on a restore where the server is reachable and its
catalog does not know the hash. Offline the catalog holds only the downloads, so
it cannot prove a hash is gone.

Known limits:

- A track removed from the server stays queued across offline launches, until a
  launch with the server reachable prunes it.
- After a cold offline launch, streamed entries have no metadata and are not
  shown. A move's destination index can be off by the hidden entries.
