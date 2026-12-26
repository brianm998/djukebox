# 3763: a missing legacy history folder is not "nothing to import"

## Decision

The legacy play-history import is marked done only after the folder was listed
and every `.txt` file in it was read. A missing folder leaves it unmarked, even
when the music directory is usable: `DJUKEBOX_HISTORY_DIR` can be on another
volume that is not mounted yet.

## Cost

A server with no legacy history folder logs one line at every start. Creating
the folder, even empty, ends that.
