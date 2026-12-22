# 3384: push history by record order, not event time

`History` keeps the events recorded since startup in order, and each /stream
session remembers how many it has sent. Event time says when a track played, not
when the server learned of it. The log grows with the history itself and is lost
on restart, which also closes every socket.

A newly connected socket is still seeded with the last hour by event time, so an
older play uploaded while a client was disconnected waits for its next full fetch.
