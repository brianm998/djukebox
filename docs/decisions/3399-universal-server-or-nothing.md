# 3399: A failed universal server build fails the release

## Decision
- `release_darwin.sh` stops when the arm64 + x86_64 server build fails. Before,
  it warned and shipped an Apple silicon only tarball, which a release run
  passed green.
- `--allow-arm64-only` restores the fallback for a local or deliberate build.
  `release.yml` does not pass it.

This replaces the fallback in [decision 1268](1268-release-darwin.md).
