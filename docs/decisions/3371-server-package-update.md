# 3371: server package update, and an open swift-crypto advisory

## Decision
- The server uses vapor/apns 5.x (APNSwift 7). 4.x holds swift-crypto below 4.0,
  which keeps it inside a critical double-free advisory (fixed in 4.5.1).
- `djukebox_server/Package.resolved` is committed complete, and CI fails when the
  server build changes it.
- swift-crypto's X25519 advisory is left open. It is fixed only in 5.1.2, and
  this APNs library allows versions below 5.0. The server's own code does not use
  X25519.

## Revisit
Raise swift-crypto once vapor/apns and APNSwift allow 5.x.
