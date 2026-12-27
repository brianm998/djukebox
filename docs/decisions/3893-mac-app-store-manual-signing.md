# 3893: manual signing for the Mac App Store build

Follows [3392](3392-ios-manual-signing.md), which did the same for iOS.

## Decision
- The Mac app is archived and exported with manual signing. There is no
  `-allowProvisioningUpdates` and no unsigned archive, so the job cannot create a
  certificate.
- The app is signed with the Apple Distribution certificate the iOS job already
  uses (`IOS_DIST_CERTIFICATE_P12_BASE64`), which Apple issues for all platforms.
- The `.pkg` is signed with a Mac Installer Distribution certificate, held as its
  own secret. An Apple Distribution certificate cannot sign installers.
- The profile is a Mac App Store Connect profile, held as a secret. The app
  target's Release configuration reads its name from `DJUKEBOX_MAC_PROFILE`,
  because a profile setting on the command line would also reach the package
  targets. The Developer ID build leaves that variable empty.
- The `.pkg` is exported locally, the app inside it is checked for every
  entitlement of `DJukeboxMac.entitlements`, and that file is uploaded with
  `altool`. The App Store Connect key only uploads.

## Secrets the owner creates
In the Apple developer account of the team in `APPLE_TEAM_ID`:

1. A **Mac Installer Distribution** certificate. In Keychain Access it is named
   `3rd Party Mac Developer Installer: <name> (<team>)`. Export it with its
   private key as a `.p12` with a password.
2. A **Mac App Store Connect** distribution profile for
   `com.brianm998.djukebox.mac` that includes the Apple Distribution certificate
   in `IOS_DIST_CERTIFICATE_P12_BASE64`.

In the repository's GitHub Actions secrets (`base64 -i <file> | pbcopy` encodes
a file):

| Secret | Value |
|---|---|
| `MAC_INSTALLER_DIST_CERTIFICATE_P12_BASE64` | the `.p12` of step 1, base64 |
| `MAC_INSTALLER_DIST_CERTIFICATE_PASSWORD` | its password |
| `MAC_APP_PROFILE_BASE64` | the `.provisionprofile` of step 2, base64 |

`IOS_DIST_CERTIFICATE_P12_BASE64` and `IOS_DIST_CERTIFICATE_PASSWORD` are reused
unchanged. The job fails, naming the secret, while any of them is missing.

## Why
Automatic signing creates a development certificate on every fresh runner, until
the account reaches its limit and the archive fails.
