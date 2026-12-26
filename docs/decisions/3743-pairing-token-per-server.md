# 3743: a pairing token belongs to one server

## Decision

- Server identity is the Bonjour service name; a typed-in address uses its
  origin (scheme, host, port). The server has no stable ID in `/version` yet.
- The token from the old `Pairing.json` does not say who issued it. It goes to
  the first server looked up after the upgrade, and is never offered to another.
  If that is the wrong server, the right one asks to pair again.
- On macOS the login keychain is used. The data protection keychain, which
  honours the accessibility class, needs a provisioned signing entitlement.

## Limits

- A service name is not proof of identity: a `_djukebox` service that copies
  the name still receives the token, and it travels over plain HTTP.
- Switching back from local mode probes the remembered IP address with the
  token before browsing again, whoever holds that address by then.
- A server found by Bonjour and the same one typed in by address are paired
  separately.
