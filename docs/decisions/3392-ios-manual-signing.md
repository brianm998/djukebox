# 3392: manual App Store signing for iOS

Replaces the iOS signing part of [1268](1268-release-darwin.md).

## Decision
- iOS is archived and exported signed, with an Apple Distribution certificate and
  two App Store profiles held as repository secrets. There is no unsigned
  archive and no `-allowProvisioningUpdates`, so no certificate is ever created.
- The signing settings are in the two targets' Release configurations, with the
  profile names passed as `DJUKEBOX_APP_PROFILE` and `DJUKEBOX_ACTIVITY_PROFILE`.
  Debug stays on automatic signing. A local Release build of the iOS app needs
  the profile installed and those two names.
- `aps-environment` is `$(APS_ENVIRONMENT)`: development in Debug, production in
  Release.
- The `.ipa` is exported locally, checked for every entitlement of
  `DJukeboxiOS.entitlements`, and that file is uploaded with `altool`. The App
  Store Connect key only uploads.

## Why
An unsigned archive has no entitlements, and the export did not add them. Signing
the archive automatically creates a development certificate on every fresh
runner.
