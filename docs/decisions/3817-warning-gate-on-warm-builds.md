# The warning gate recompiles this repository's code every time

**Problem.** An incremental build does not repeat the warnings of a file it has
already compiled. CI got away with it because a failed job saves no cache; a
MASON checkout keeps its build directory, so a second run of the same tree
passed the warning.

**Decision.** `scripts/ci/` deletes the intermediates of this repository's own
packages and Xcode projects before each build. Dependencies stay built, so the
cost is one compile of our own code.

`build-app.sh` also sets `SYMROOT` and `OBJROOT`: an Xcode set to a custom build
location otherwise puts intermediates outside the derived data, where they are
not deleted.

**The app suites.** An app has no tests in its suite, so `build` does the work
and leaves a stamp on success; `command` only reports the stamp. A `command` run
without a passing build is red.
