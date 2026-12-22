# 3379: the offline library lives in Application Support

## Decision

- Downloads and their database are not in Caches: iOS may empty it, losing the
  music and any plays not yet uploaded. They are excluded from backup, since the
  server can supply the music again.
- The move is one rename of the whole directory, so the database is never
  separated from its WAL. If it fails, that launch uses the old directory.
- A file with no row gets one from its tags, marked by an empty `Filename`, until
  the server's track list supplies the real metadata.

## Consequences

- Deleting only the database loses pending history; only rows can be rebuilt.
- Until the server has been reached, a rebuilt row may show "Unknown Artist".
