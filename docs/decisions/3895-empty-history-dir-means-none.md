# 3895: an empty `DJUKEBOX_HISTORY_DIR` means no legacy history

## Decision

Set but empty, `DJUKEBOX_HISTORY_DIR` skips the legacy import quietly. The import
is not marked done. Unset keeps the default folder, and a named folder that is
missing is still retried (decision 3763).

## Why

A Mac with no old history needs a way to say so without logging an error at every
start. Leaving the import unmarked means a folder named later is still imported.
