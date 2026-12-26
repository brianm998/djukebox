# Shared by scripts/ci/*.sh (sourced, not run). Sets $root and works from it.
set -euo pipefail
# Physical path: the warning gate matches the compiler's paths by prefix.
root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
cd "$root"

# An incremental build does not repeat the warnings of a file it has already
# compiled, so a warm build directory would pass a warning. Drop the
# intermediates of this repository's own packages and projects (dependencies'
# stay), so they compile, and warn, again.
forget_own_builds() {
  local products="$1" name
  [[ -d "$products" ]] || return 0
  while IFS= read -r name; do
    find "$products" -type d -path "*/Intermediates.noindex/$name.build" -prune -exec rm -rf {} +
  done < <(own_names)
}

own_names() {
  local found
  find "$root" -maxdepth 4 -name '.*' -prune -o \
    \( -name Package.swift -o -name '*.xcodeproj' \) -print \
    | while IFS= read -r found; do
        case "$found" in
          */Package.swift) basename "$(dirname "$found")" ;;
          *) basename "$found" .xcodeproj ;;
        esac
      done
}
