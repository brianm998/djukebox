# 3881: the local player does not remove finished items itself

The doghouse keeps one item in its `AVQueuePlayer`. At the end of a track the
next one is inserted behind the finished item, which is then removed, so there
is no moment without an item (in the background or CarPlay, iOS may treat that
as the end of playback). This is preventive: no stall has been traced to it.

For that, `actionAtItemEnd` is `.none`. With the default, `.advance`, the player
drops the finished item before the end-of-track notification reaches the main
thread. The consequence: only `advance(after:)` moves the queue on.

Rejected: preloading the next track during playback, which breaks the one-item
rule (see the comment at the top of `AVDoghouseAudioPlayer.swift`).
