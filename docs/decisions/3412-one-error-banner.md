# 3412: one error banner, fed by the track fetcher

User actions run through `TrackFetcher.perform`, or call `TrackFetcher.report`
when they fail, and each screen shows the fetcher's `userError`. A browse
window's fetcher forwards to the shared one. The pairing sheet and the volume
sheet also show their own failure, because a sheet can cover the banner.

Automatic work (queue polling, catalog retries, saved gain and history fetches)
does not raise the banner; the Refresh buttons do.
