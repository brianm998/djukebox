# 3760: TrackFetcher loads on start(), not from a setter

The first catalog load used to be a side effect of the `useLocalContentOnly`
setter, which therefore reloaded on every assignment.

- `initialize(with:)` sets the mode without loading; the owner then calls
  `start()`. `Client.init` does both.
- The setter loads only when the value changes. To reload in the same mode,
  call `refreshTracks()`.
