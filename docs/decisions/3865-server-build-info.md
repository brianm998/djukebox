# 3865: How an app tells that the server is older

- Packaging or installing writes `build-info.json` beside `Run` (build number if
  CI gave one, short commit, commit date in UTC). `/version` reports it; all
  three fields are optional in both directions.
- Apps carry `DJukeboxCommit` and `DJukeboxCommitDate` in Info.plist, stamped by
  `release_darwin.sh`.
- The server is older if its commit date is before the app's, or `/version`
  answers 404. Commit dates, not build numbers: source installs have none.
- No notice when either side has no date (404 aside). So a server that has
  `/version` but predates this change is not flagged: it looks the same as a
  current one run from a checkout, and a false warning was judged worse.
