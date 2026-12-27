# 3929: a failed first install stays installed

- The agent is not removed: launchd keeps trying, for example until a music
  volume is mounted, and Server Setup says so.
- If the database was never created, a retry may create it, without `--new-db`
  too: the first install was already allowed to, and Server Setup omits the
  option once a plist is installed.
- A database that does exist after the failed install is remembered as usual, so
  one on a disk that later goes missing is not replaced by an empty one.
