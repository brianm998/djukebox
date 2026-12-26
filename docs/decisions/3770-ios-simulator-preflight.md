# 3770: a missing iOS platform is a `swift-client-MISSING` preflight

Task #4073 went red because the node's Xcode had not downloaded its iOS
platform, which no change could fix.

- The preflight prints one `swift-client-MISSING` line naming the node and the
  Xcode, and exits 69.
- The iphonesimulator SDK ships inside Xcode, so its presence proves nothing
  about the platform. The preflight also reads `xcodebuild -showdestinations`
  for `iOS <version> is not installed`.
- Only those two signs count as missing. Any other destination failure may come
  from the change, so it is left to the build to report.
