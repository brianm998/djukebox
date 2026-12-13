# 2360: MASON starts DJukebox release builds

Supersedes [decision 1267](1267-release-tags.md).

Start a release with **Release now** in MASON or `mason release start djukebox`.
MASON gates the build on green CI, prepares the version bump, creates the GitHub
draft titled `{version} (build {build})` with release notes, and pushes
`release/{version}-{build}`. The workflow accepts that tag or the `version`,
`build`, and `dry_run` dispatch inputs.

The workflow checks signing credentials before starting a MASON build. It
builds and notarizes the macOS assets, uploads the iOS archive to TestFlight,
and uploads the two macOS assets after verifying that the GitHub release is
still a draft. A dry run can use the requested version before the bump commit
and skips TestFlight, workflow artifact, and draft release uploads. A manual
dispatch without a build number runs the workflow's own Check job and retains
the signing-secret fallbacks.
