# 1267: Releases used manually pushed `release/<version>` tags

Superseded by [decision 2360](2360-mason-release-train.md).

## Decision
- The release helper tagged HEAD as `release/<version>`, taking the version
  from `scripts/version.sh`, and pushed the tag. It took no arguments.
- `.github/workflows/release.yml` runs on `release/*` tags, fails if the tag
  suffix differs from `scripts/version.sh`, and publishes a draft release only
  from such a tag.
- Hand-made `v*` tags no longer trigger anything.

## Why
Deriving the tag from the code keeps the tag, release name and file names from
disagreeing. The helper followed the release flow in nighttime_timelapse_airplane_remover.
