# 3443: which requests count as foreign

- `Origin` alone is not enough: a page's link or image to `/stop` sends none.
  `Sec-Fetch-Site` of `cross-site` or `same-site` is refused too. A browser too
  old to send it can still do this.
- `Host` may be any IP address (not `0.0.0.0` or `::`) or a name that public DNS
  can't point elsewhere, so manual connection by a local name keeps working.
  Other names need `DJUKEBOX_ALLOWED_HOSTS`.
- A full pairing table refuses newcomers. Devices at four or more addresses can
  therefore fill it for the 5 minutes a request lives.
