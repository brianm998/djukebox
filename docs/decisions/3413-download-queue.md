# 3413: downloads run three at a time, on their own session

Status: accepted (task 3668)

All downloads go through one queue (`TrackDownloads`), at most three at once, on
a `URLSession` of their own so pause and skip never wait behind them. A finished
download is counted against the artist and album totals kept from the last full
pass, and those finishing within 250 ms are published together.

A background session was considered and not used. It needs delegate callbacks,
app-delegate wiring to relaunch for finished transfers and a persisted record of
what was asked for. A batch therefore still stops while iOS has the app
suspended.

The list of failed downloads is kept in memory only; it is gone after a restart.
