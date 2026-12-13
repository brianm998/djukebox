# 1259: One version, defined in DJukeboxCommon

## Decision
`DJukeboxVersion.current` (DJukeboxCommon) is the version. `scripts/version.sh`
prints it for anything that is not Swift.

- The Xcode projects repeat it as `MARKETING_VERSION`, so a plain build in Xcode
  is correct; CI fails when either project disagrees with the script.
- Release builds set `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` to the
  version and build resolved by the workflow. Manual builds without a build
  input use the GitHub run number and attempt.
- The version in a release tag or dispatch must agree with the script for a
  real build. A dry run can build the requested version before the bump commit.

## To release
Use **Release now** in MASON or run `mason release start djukebox`. MASON
prepares the version bump and tags the build as `release/{version}-{build}`.
See [decision 2360](2360-mason-release-train.md).
