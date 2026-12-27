# AVFAudio callbacks hold no strong reference to the player

A callback that runs on an AVFAudio thread must not retain `MacAudioPlayer`,
not even for `guard let self` or `self?.`. If that is the last reference,
`deinit` releases the engine on that thread, which traps or can deadlock.

Capture what the callback needs (the dispatch queue, the meter lock) and take
`[weak self]` again inside the block on `dispatchQueue`.
