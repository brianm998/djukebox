# Stream with the token in a header, not a signed URL

The server keeps only the SHA256 of each token. A signed URL would have to be
keyed by something the server holds, so a leaked database could forge URLs.

So the client sends `Authorization`, using `URLRequest` for downloads and, for
playback, `AVURLAssetHTTPHeaderFieldsKey`. That option has no public constant in
AVFoundation; if it stops working, the public alternative is
`AVURLAssetHTTPCookiesKey`, which needs the server to read a cookie.
