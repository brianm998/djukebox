# 3904: Play Forever while the server is unreachable

- Only with Play Forever on, a stream that would be held as unreachable is left
  at the head of the queue and a queued download, else a picked one, plays.
- Until the server answers, streams are passed over and only downloads picked.
  Then the current song finishes and the queued streams play from their starts.
- Play, Clear Queue and switching Play Forever off also forget the failure.
- After `maxAutomaticRetries` answers with no stream played to its end, the
  server isn't asked again and playback stays on downloads.
- With no download to play (the one just ending can't be picked again) the
  stream is held and the player pauses, as with Play Forever off.
- Known limit: this acts when AVFoundation reports the failure. A stream that
  sits buffering without failing is not covered.
