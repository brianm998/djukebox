# 3863: restarting playback that was paused from outside the app

- A stall is: the app wants to play, there is an item short of its end, and the
  player is `.paused`. Buffering (`.waitingToPlayAtSpecifiedRate`) is not one.
- After a grace period of 1 s it calls `play()`, up to 3 times. Then it sets
  `isPaused`, so the app, lock screen and CarPlay show the truth.
- `isPaused` stays false during the retries, so an interruption that is reported
  late still finds a playing queue and resumes it afterwards.
- No restart after an audio-session interruption began and has not ended, or
  after the output route was lost. A user's Play lifts both. A lost route must
  never lead to playback from the phone's speaker.
- It does not call `AVAudioSession.setActive`, which broke offline playback
  before.
