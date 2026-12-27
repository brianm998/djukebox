# What a runnable server is made of. Sourced by install_launch_agent.sh and by
# release_darwin.sh, so the file list lives only here.
# bash 3.2 compatible; defines names and functions, does nothing else.

# shipped in the release tarball beside bin/, relative to djukebox_server/
SERVER_PAYLOAD_TEMPLATE=launchd/com.brianm998.djukebox.plist.template
SERVER_PAYLOAD_SCRIPTS="scripts/install_launch_agent.sh scripts/uninstall_launch_agent.sh scripts/server_payload.sh"
SERVER_PAYLOAD_DYLIB=libswiftCompatibilitySpan.dylib
# beside Run; the server reads it to say which build it is
SERVER_PAYLOAD_BUILD_INFO=build-info.json

# server_payload_commit SRC, server_payload_commit_date SRC
# The short commit and its date (UTC) of the checkout holding SRC/Package.swift.
# Fail when SRC is not tracked by git (not some unrelated repository around it).
server_payload_commit() {
  git -C "$1" ls-files --error-unmatch Package.swift >/dev/null 2>&1 || return 1
  git -C "$1" rev-parse --short HEAD 2>/dev/null
}
server_payload_commit_date() {
  git -C "$1" ls-files --error-unmatch Package.swift >/dev/null 2>&1 || return 1
  TZ=UTC git -C "$1" log -1 --date=format-local:%Y-%m-%dT%H:%M:%SZ --format=%cd 2>/dev/null
}

# server_payload_build_info SRC OUT_DIR [BUILD_NUMBER]
# Writes OUT_DIR/build-info.json from SRC's checkout; writes nothing when there
# is no git to ask (the server works without it).
server_payload_build_info() {
  local src="$1" out="$2" build="${3:-}" commit date
  commit="$(server_payload_commit "$src")" || return 0
  date="$(server_payload_commit_date "$src")" || return 0
  case "$build" in *[!0-9A-Za-z._-]*) build="";; esac
  {
    printf '{'
    [ -z "$build" ] || printf '"build":"%s",' "$build"
    printf '"commit":"%s","date":"%s"}\n' "$commit" "$date"
  } > "$out/$SERVER_PAYLOAD_BUILD_INFO" || { echo "error: cannot write $out/$SERVER_PAYLOAD_BUILD_INFO" >&2; return 1; }
}

# server_payload_copy SRC DEST_DIR
# Replaces rather than overwrites: macOS kills a signed binary rewritten in place.
server_payload_copy() {
  local dest="$2/$(basename "$1")"
  rm -rf "$dest" && cp -R "$1" "$dest" || { echo "error: copy of $1 failed" >&2; return 1; }
}

# server_payload_stage BIN_DIR OUT_DIR [prebuilt]
# Copies Run, its resource bundles and the Swift compatibility dylib from BIN_DIR
# into OUT_DIR. With "prebuilt", BIN_DIR is already a complete payload (its
# build-info file is kept) and no
# developer tool is used (a Mac without Xcode can install it).
server_payload_stage() {
  local src="$1" out="$2" prebuilt="${3:-}" b usr span
  [ -x "$src/Run" ] || { echo "error: no Run binary in $src" >&2; return 1; }
  mkdir -p "$out" || return 1
  server_payload_copy "$src/Run" "$out" || return 1
  for b in "$src"/*.bundle; do
    [ -e "$b" ] || continue
    server_payload_copy "$b" "$out" || return 1
  done
  if [ "$prebuilt" = prebuilt ] && [ -f "$src/$SERVER_PAYLOAD_BUILD_INFO" ]; then
    server_payload_copy "$src/$SERVER_PAYLOAD_BUILD_INFO" "$out" || return 1
  fi
  if [ -f "$src/$SERVER_PAYLOAD_DYLIB" ]; then
    server_payload_copy "$src/$SERVER_PAYLOAD_DYLIB" "$out" || return 1
  elif [ "$prebuilt" != prebuilt ] && xcrun otool -L "$src/Run" | grep "$SERVER_PAYLOAD_DYLIB" >/dev/null; then
    usr="$(dirname "$(dirname "$(xcrun --find swift)")")"
    span="$usr/lib/swift-5.5/macosx/$SERVER_PAYLOAD_DYLIB"
    [ -f "$span" ] || span="$(find "$usr/lib" -path '*macosx*' -name "$SERVER_PAYLOAD_DYLIB" 2>/dev/null | head -1)"
    if [ -z "$span" ] || [ ! -f "$span" ]; then
      echo "error: Run links $SERVER_PAYLOAD_DYLIB but it was not found in the toolchain" >&2
      return 1
    fi
    server_payload_copy "$span" "$out" || return 1
  fi
  # A universal build has no rpath to its own directory, and the dylib is weakly
  # linked, so without one it is silently not loaded. This voids the signature:
  # callers sign afterwards.
  if [ "$prebuilt" != prebuilt ] && [ -f "$out/$SERVER_PAYLOAD_DYLIB" ] \
      && ! xcrun otool -l "$out/Run" | grep ' path @loader_path (' >/dev/null; then
    xcrun install_name_tool -add_rpath @loader_path "$out/Run" || { echo "error: cannot add an rpath to Run" >&2; return 1; }
  fi
}

# server_payload_sign DIR IDENTITY [codesign options...]
# Signs the dylibs in DIR, then Run. SwiftPM's resource bundles hold only
# privacy manifests, with no code and no Info.plist, so codesign rejects them
# ("bundle format unrecognized"); they are left unsigned.
server_payload_sign() {
  local dir="$1" identity="$2" f
  shift 2
  for f in "$dir"/*.dylib; do
    [ -e "$f" ] || continue
    codesign --force --sign "$identity" "$@" "$f" || { echo "error: codesign failed for $f" >&2; return 1; }
  done
  codesign --force --sign "$identity" "$@" --identifier com.brianm998.djukebox.server "$dir/Run" \
    || { echo "error: codesign failed for $dir/Run" >&2; return 1; }
}
