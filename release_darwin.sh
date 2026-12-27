#!/bin/bash
# Builds, signs and notarizes the DJukebox release artifacts on a Mac. The
# release workflow runs this same script, one target per job.
#
# usage: ./release_darwin.sh [--server] [--mac] [--ios] [--mac-appstore] [--dist DIR] [--unsigned]
#                            [--allow-arm64-only]
#   With no target, --server, --mac and --ios are built. Output goes to DIR (default dist/):
#     --server  djukebox-server-macos-<version>.tar.gz, and
#               DJukebox-Server-<version>.dmg with the setup app holding the same
#               server
#     --mac     DJukebox-<version>.dmg
#     --ios     DJukeboxiOS-<version>.xcarchive and .ipa; the signed .ipa is
#               checked and then uploaded to TestFlight
#     --mac-appstore  DJukeboxMac-AppStore-<version>.xcarchive and a .pkg in
#               DJukeboxMac-AppStore-<version>/; the signed app is checked and
#               then uploaded to TestFlight
#   --unsigned    server only: ad hoc signatures, no notarization (not releasable)
#   --allow-arm64-only  server only: if a universal (arm64 + x86_64) build of the
#       server or its setup app fails, build for Apple silicon alone instead of
#       failing
#
# Environment:
#   APPLE_API_KEY_ID, APPLE_API_ISSUER_ID and either APPLE_API_KEY_PATH (a .p8
#       file) or APPLE_API_KEY_P8_BASE64: the App Store Connect API key, used to
#       notarize and to upload App Store builds. It signs nothing. Without it
#       --ios is skipped.
#   IOS_DIST_CERTIFICATE_P12_BASE64, IOS_DIST_CERTIFICATE_PASSWORD: the Apple
#       Distribution certificate that signs the iOS app and the Mac App Store one
#   IOS_APP_PROFILE_BASE64, IOS_ACTIVITY_PROFILE_BASE64: the App Store profiles of
#       the iOS app and its Live Activity extension
#   MAC_APP_PROFILE_BASE64: the Mac App Store profile of the Mac app
#   MAC_INSTALLER_DIST_CERTIFICATE_P12_BASE64,
#   MAC_INSTALLER_DIST_CERTIFICATE_PASSWORD: the Mac Installer Distribution
#       certificate that signs the Mac App Store .pkg
#   APPLE_TEAM_ID  default: DEVELOPMENT_TEAM in the Xcode project
#   APPLE_CERTIFICATE_P12_BASE64, APPLE_CERTIFICATE_PASSWORD, KEYCHAIN_PASSWORD
#       optional: a Developer ID Application certificate to import into a
#       temporary keychain. Without it the login keychains are searched.
#   VERSION        marketing and artifact version (default: scripts/version.sh)
#   BUILD_NUMBER   CFBundleVersion (default: the Actions run number.attempt, or 1)
#   DRY_RUN        true skips TestFlight uploads; the .ipa (checked) and the Mac
#       package are still exported
#
# bash 3.2 compatible.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() { echo "error: $*" >&2; exit 1; }
step() { echo ""; echo "==> $*"; }
usage() { echo "usage: $0 [--server] [--mac] [--ios] [--mac-appstore] [--dist DIR] [--unsigned] [--allow-arm64-only]"; }

DO_SERVER=0
DO_MAC=0
DO_IOS=0
DO_MAC_APPSTORE=0
UNSIGNED=0
ALLOW_ARM64_ONLY=0
DIST="$ROOT/dist"
while [ $# -gt 0 ]; do
  case "$1" in
    --server) DO_SERVER=1; shift;;
    --mac) DO_MAC=1; shift;;
    --ios) DO_IOS=1; shift;;
    --mac-appstore) DO_MAC_APPSTORE=1; shift;;
    --unsigned) UNSIGNED=1; shift;;
    --allow-arm64-only) ALLOW_ARM64_ONLY=1; shift;;
    --dist) [ $# -ge 2 ] || die "--dist needs a directory"; DIST="$2"; shift 2;;
    -h|--help) usage; exit 0;;
    *) usage >&2; die "unknown option: $1";;
  esac
done
if [ $((DO_SERVER + DO_MAC + DO_IOS + DO_MAC_APPSTORE)) -eq 0 ]; then
  DO_SERVER=1; DO_MAC=1; DO_IOS=1
fi

VERSION="${VERSION:-$("$ROOT/scripts/version.sh")}" || die "cannot read the version"
if [ -n "${BUILD_NUMBER:-}" ]; then
  BUILD="$BUILD_NUMBER"
elif [ -n "${GITHUB_RUN_NUMBER:-}" ]; then
  BUILD="$GITHUB_RUN_NUMBER.${GITHUB_RUN_ATTEMPT:-1}"
else
  BUILD=1
fi

mkdir -p "$DIST"
DIST="$(cd "$DIST" && pwd)"

# which commit this is, stamped into the apps and the server tarball (empty
# outside a git checkout)
. "$ROOT/djukebox_server/scripts/server_payload.sh"
COMMIT="$(server_payload_commit "$ROOT/djukebox_server")" || COMMIT=""
COMMIT_DATE="$(server_payload_commit_date "$ROOT/djukebox_server")" || COMMIT_DATE=""

MAC_PROJECT="$ROOT/mac_client/DJukeboxMac/DJukeboxMac.xcodeproj"
IOS_PROJECT="$ROOT/ios_client/DJukeboxiOS/DJukeboxiOS.xcodeproj"

# ── Temporary keys and keychain, removed on exit ──────────────────────────────
WORK="$(mktemp -d "${TMPDIR:-/tmp}/djukebox-release.XXXXXX")"
KEYCHAIN=""
KEYCHAIN_PW=""
OLD_KEYCHAINS=()
INSTALLED_PROFILES=()
cleanup() {
  local profile
  for profile in ${INSTALLED_PROFILES[@]+"${INSTALLED_PROFILES[@]}"}; do
    rm -f "$profile"
  done
  if [ -n "$KEYCHAIN" ]; then
    if [ ${#OLD_KEYCHAINS[@]} -gt 0 ]; then
      security list-keychains -d user -s "${OLD_KEYCHAINS[@]}" || true
    fi
    security delete-keychain "$KEYCHAIN" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ── Credentials ───────────────────────────────────────────────────────────────
team_id() { # project
  local from_project
  from_project="$(sed -n 's/^[[:space:]]*DEVELOPMENT_TEAM = \([A-Z0-9]*\);.*/\1/p' "$1/project.pbxproj" | head -1)"
  if [ -n "${APPLE_TEAM_ID:-}" ]; then
    if [ -n "$from_project" ] && [ "$from_project" != "$APPLE_TEAM_ID" ]; then
      echo "warning: APPLE_TEAM_ID differs from DEVELOPMENT_TEAM in $1; using APPLE_TEAM_ID" >&2
    fi
    echo "$APPLE_TEAM_ID"
  else
    [ -n "$from_project" ] || die "set APPLE_TEAM_ID"
    echo "$from_project"
  fi
}

# Sets API_KEY; returns 1 when the App Store Connect key is not configured.
API_KEY=""
load_api_key() {
  [ -n "${APPLE_API_KEY_ID:-}" ] && [ -n "${APPLE_API_ISSUER_ID:-}" ] || return 1
  if [ -n "${APPLE_API_KEY_PATH:-}" ]; then
    [ -f "$APPLE_API_KEY_PATH" ] || die "APPLE_API_KEY_PATH: no such file"
    API_KEY="$(cd "$(dirname "$APPLE_API_KEY_PATH")" && pwd)/$(basename "$APPLE_API_KEY_PATH")"
  elif [ -n "${APPLE_API_KEY_P8_BASE64:-}" ]; then
    API_KEY="$WORK/AuthKey_${APPLE_API_KEY_ID}.p8"
    (umask 077; echo "$APPLE_API_KEY_P8_BASE64" | base64 --decode > "$API_KEY") \
      || die "cannot decode APPLE_API_KEY_P8_BASE64"
  else
    return 1
  fi
}

# import_certificate BASE64_VAR PASSWORD_VAR [security import options]
# Imports the .p12 in $BASE64_VAR into the temporary keychain, creating the
# keychain the first time. Does nothing when the variable is empty.
import_certificate() {
  local data_var="$1" password_var="$2" p12="$WORK/certificate.p12" line
  shift 2
  [ -n "${!data_var:-}" ] || return 0
  step "Importing $data_var into a temporary keychain"
  (umask 077; echo "${!data_var}" | base64 --decode > "$p12") \
    || die "cannot decode $data_var"
  if [ -z "$KEYCHAIN" ]; then
    KEYCHAIN_PW="${KEYCHAIN_PASSWORD:-$(uuidgen)}"
    while IFS= read -r line; do
      OLD_KEYCHAINS[${#OLD_KEYCHAINS[@]}]="$line"
    done < <(security list-keychains -d user | sed 's/^[[:space:]]*"//; s/"[[:space:]]*$//')
    KEYCHAIN="$WORK/build.keychain-db"
    security create-keychain -p "$KEYCHAIN_PW" "$KEYCHAIN"
    security set-keychain-settings -lut 21600 "$KEYCHAIN"
    security unlock-keychain -p "$KEYCHAIN_PW" "$KEYCHAIN"
  fi
  security import "$p12" -k "$KEYCHAIN" -P "${!password_var:-}" \
    -T /usr/bin/codesign -T /usr/bin/security "$@" \
    || die "cannot import $data_var; is $password_var right?"
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PW" "$KEYCHAIN" >/dev/null
  security list-keychains -d user -s "$KEYCHAIN" ${OLD_KEYCHAINS[@]+"${OLD_KEYCHAINS[@]}"}
  rm -f "$p12"
}

# Sets TEAM, and IDENTITY to the SHA-1 of the team's Developer ID Application
# certificate; also requires the notarization key.
TEAM=""
IDENTITY=""
need_developer_id() {
  [ -n "$IDENTITY" ] && return 0
  load_api_key || die "notarizing needs APPLE_API_KEY_ID, APPLE_API_ISSUER_ID and the .p8 key"
  TEAM="$(team_id "$MAC_PROJECT")"
  import_certificate APPLE_CERTIFICATE_P12_BASE64 APPLE_CERTIFICATE_PASSWORD
  local found
  found="$(security find-identity -v -p codesigning ${KEYCHAIN:+"$KEYCHAIN"} \
    | grep "\"Developer ID Application: .*($TEAM)\"" | head -1)" || true
  [ -n "$found" ] || die "no 'Developer ID Application: … ($TEAM)' identity in the keychain"
  IDENTITY="$(echo "$found" | awk '{print $2}')"
  echo "signing identity: $(echo "$found" | sed 's/^[^"]*"//; s/"$//')"
}

# notarize FILE  (a .zip or .dmg)
notarize() {
  local result="$WORK/notary.json" status id
  step "Notarizing $(basename "$1")"
  # notarytool can exit 0 for a rejected submission, so read the status
  xcrun notarytool submit "$1" \
    --key "$API_KEY" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER_ID" \
    --wait --output-format json > "$result" || { cat "$result" >&2; die "notarytool submit failed"; }
  cat "$result"; echo ""
  status="$(plutil -extract status raw -o - "$result")" || die "no status from notarytool"
  if [ "$status" != Accepted ]; then
    id="$(plutil -extract id raw -o - "$result")" || id=""
    [ -z "$id" ] || xcrun notarytool log "$id" \
      --key "$API_KEY" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER_ID" >&2 || true
    die "notarization of $(basename "$1") ended as $status"
  fi
}

# ── Disk images ───────────────────────────────────────────────────────────────
create_dmg() { # app dmg volume_name
  local kb
  step "Creating $(basename "$2")"
  # hdiutil's own estimate can be too small ("No space left on device"), so give
  # the image room; UDZO compresses the unused part away
  kb="$(du -sk "$1" | awk '{print $1}')"
  hdiutil create -volname "$3" -srcfolder "$1" -size "$((kb * 3 / 2 + 20480))k" -ov -format UDZO "$2"
}

# notarized_dmg APP DMG VOLUME_NAME
# Notarizes and staples the signed APP, then puts it in DMG, which is signed,
# notarized and stapled too.
notarized_dmg() {
  local app="$1" dmg="$2" zip
  zip="$WORK/$(basename "$app" .app).zip"
  ditto -c -k --keepParent "$app" "$zip"
  notarize "$zip"
  xcrun stapler staple "$app"
  spctl --assess --type execute --verbose=2 "$app"

  create_dmg "$app" "$dmg" "$3"
  codesign --force --sign "$IDENTITY" --timestamp "$dmg"
  notarize "$dmg"
  xcrun stapler staple "$dmg"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$dmg"
}

# ── Server ────────────────────────────────────────────────────────────────────
build_server() {
  local server="$ROOT/djukebox_server" name="djukebox-server-macos-$VERSION"
  local stage="$DIST/$name" products f
  local dmg="$DIST/DJukebox-Server-$VERSION.dmg"
  local arch_flags=(--arch arm64 --arch x86_64)

  step "Building the server $VERSION (arm64 + x86_64)"
  if ! swift build -c release --package-path "$server" "${arch_flags[@]}"; then
    [ "$ALLOW_ARM64_ONLY" -eq 1 ] \
      || die "the universal server build failed (--allow-arm64-only builds for Apple silicon alone)"
    echo "WARNING: the universal build failed; BUILDING ARM64 ONLY." >&2
    echo "WARNING: this server will not run on an Intel Mac." >&2
    arch_flags=(--arch arm64)
    swift build -c release --package-path "$server" "${arch_flags[@]}"
  fi
  products="$(swift build -c release --package-path "$server" "${arch_flags[@]}" --show-bin-path)"

  step "Packaging $name"
  rm -rf "$stage" "$stage.tar.gz" "$dmg"
  mkdir -p "$stage/scripts" "$stage/launchd"
  server_payload_stage "$products" "$stage/bin"
  # a build number only when CI (or the caller) gave one
  server_payload_build_info "$server" "$stage/bin" "${BUILD_NUMBER:-${GITHUB_RUN_NUMBER:+$BUILD}}"
  cp "$server/$SERVER_PAYLOAD_TEMPLATE" "$stage/$SERVER_PAYLOAD_TEMPLATE"
  for f in $SERVER_PAYLOAD_SCRIPTS; do
    cp "$server/$f" "$stage/$f"
  done
  echo "architectures: $(xcrun lipo -archs "$stage/bin/Run")"

  if [ "$UNSIGNED" -eq 1 ]; then
    echo "WARNING: --unsigned: ad hoc signature, not notarized. Not for release." >&2
    server_payload_sign "$stage/bin" -
  else
    server_payload_sign "$stage/bin" "$IDENTITY" --options runtime --timestamp
    codesign --verify --strict --verbose=2 "$stage/bin/Run"
    # notarytool takes no tarballs, and a bare binary cannot be stapled:
    # Gatekeeper looks the ticket up online.
    ditto -c -k --keepParent "$stage" "$WORK/$name.zip"
    notarize "$WORK/$name.zip"
  fi

  COPYFILE_DISABLE=1 tar -czf "$stage.tar.gz" -C "$DIST" "$name"
  echo "wrote $stage.tar.gz"

  build_server_setup_dmg "$stage" "$dmg"
}

# The setup app around the server payload in $1, which is already signed: the app
# signature seals those files and leaves their own signatures alone.
build_server_setup_dmg() { # payload dmg
  local out="$WORK/server-setup" app volume="DJukebox Server"
  local app_flags=()
  [ "$ALLOW_ARM64_ONLY" -eq 0 ] || app_flags=(--allow-arm64-only)

  step "Building the server setup app $VERSION ($BUILD)"
  "$ROOT/scripts/build_server_setup_app.sh" --payload "$1" --version "$VERSION" --build "$BUILD" \
    --out "$out" ${app_flags[@]+"${app_flags[@]}"}
  app="$out/DJukebox Server Setup.app"

  if [ "$UNSIGNED" -eq 1 ]; then
    echo "WARNING: --unsigned: $(basename "$2") is ad hoc signed, not notarized. Not for release." >&2
    codesign --verify --deep --strict --verbose=2 "$app"
    create_dmg "$app" "$2" "$volume"
    codesign --force --sign - "$2"
  else
    codesign --force --sign "$IDENTITY" --options runtime --timestamp "$app"
    codesign --verify --deep --strict --verbose=2 "$app"
    notarized_dmg "$app" "$2" "$volume"
  fi
  echo "wrote $2"
}

# ── Mac app ───────────────────────────────────────────────────────────────────
build_mac() {
  local archive="$DIST/DJukeboxMac-$VERSION.xcarchive" export_dir="$WORK/mac-export"
  local options="$WORK/MacExportOptions.plist" dmg="$DIST/DJukebox-$VERSION.dmg" app

  step "Archiving the Mac app $VERSION ($BUILD)"
  rm -rf "$archive" "$dmg"
  xcodebuild archive \
    -project "$MAC_PROJECT" \
    -scheme DJukebox \
    -archivePath "$archive" \
    -destination 'generic/platform=macOS' \
    MARKETING_VERSION="$VERSION" \
    CURRENT_PROJECT_VERSION="$BUILD" \
    DJUKEBOX_COMMIT="$COMMIT" \
    DJUKEBOX_COMMIT_DATE="$COMMIT_DATE" \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="$IDENTITY" \
    DEVELOPMENT_TEAM="$TEAM"

  cat > "$options" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>teamID</key>
    <string>$TEAM</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>$IDENTITY</string>
</dict>
</plist>
EOF
  xcodebuild -exportArchive \
    -archivePath "$archive" \
    -exportPath "$export_dir" \
    -exportOptionsPlist "$options"
  app="$(find "$export_dir" -maxdepth 1 -name '*.app' | head -1)"
  [ -n "$app" ] || die "no .app was exported"

  notarized_dmg "$app" "$dmg" DJukebox
  echo "wrote $dmg"
}

# ── TestFlight ────────────────────────────────────────────────────────────────
# Run a command, streaming its output and keeping a copy in dist/logs/NAME.log.
# pipefail (set above) keeps the command's failure status.
run_logged() {
  local name="$1"; shift
  "$@" 2>&1 | tee "$DIST/logs/$name.log"
}

# App Store Connect holds a build at "Missing Compliance" unless the app itself
# answers the encryption question, so check what was archived before uploading.
check_encryption_declaration() { # platform archive
  local platform="$1" apps="$2/Products/Applications" plist value found=0
  local contents=""
  [ "$platform" = iOS ] || contents="Contents/"
  for plist in "$apps"/*.app/"$contents"Info.plist; do
    [ -f "$plist" ] || continue
    found=1
    # xml1 keeps the type: a string "false" is not the boolean
    value="$(plutil -extract ITSAppUsesNonExemptEncryption xml1 -o - "$plist" 2>/dev/null)" || value=""
    case "$value" in
      *"<false/>"*) ;;
      *) die "$platform archive: ITSAppUsesNonExemptEncryption must be the boolean false in $plist";;
    esac
  done
  [ "$found" -eq 1 ] || die "$platform archive: no app Info.plist under $apps"
}

# ── iOS signing and the signed app ────────────────────────────────────────────
IOS_APP_ID=com.brianm998.djukebox.mac
IOS_ACTIVITY_ID=com.brianm998.djukebox.mac.LiveActivity
IOS_ENTITLEMENTS="$ROOT/ios_client/DJukeboxiOS/DJukeboxiOS/DJukeboxiOS.entitlements"
IOS_TEAM=""
IOS_IDENTITY=""
IOS_APP_PROFILE=""
IOS_ACTIVITY_PROFILE=""

plist_value() { # plist colon:separated:path
  /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null
}

entitlement_keys() { # [entitlements file; default: the iOS one]
  plutil -convert xml1 -o - "${1:-$IOS_ENTITLEMENTS}" | sed -n 's:.*<key>\(.*\)</key>.*:\1:p'
}

# check_expiry NAME DATE  (ISO 8601 UTC, which sorts as text)
check_expiry() {
  local now soon
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  soon="$(date -u -v+30d +%Y-%m-%dT%H:%M:%SZ)"
  [[ "$2" > "$now" ]] || die "$1 expired on $2"
  [[ "$2" > "$soon" ]] || echo "warning: $1 expires within 30 days, on $2" >&2
}

# check_certificate_expiry NAME COMMON_NAME SHA1
check_certificate_expiry() {
  local pem="$WORK/distribution.pem" end
  security find-certificate -a -c "$2" -Z -p "$KEYCHAIN" | awk -v sha="$3" '
    /^SHA-1 hash:/ { wanted = ($3 == sha) }
    wanted && /BEGIN CERTIFICATE/ { copy = 1 }
    copy { print }
    /END CERTIFICATE/ { copy = 0 }' > "$pem"
  end="$(openssl x509 -noout -enddate -in "$pem")" || die "cannot read $1"
  # "notAfter=Jan  2 03:04:05 2027 GMT"
  end="$(LC_ALL=C date -j -u -f '%b %d %T %Y %Z' "${end#notAfter=}" +%Y-%m-%dT%H:%M:%SZ)" \
    || die "cannot read the expiry date of $1"
  check_expiry "$1" "$end"
}

# Imports the Apple Distribution certificate, once, and sets IOS_IDENTITY to its
# SHA-1. It signs the iOS app and the Mac App Store one, for team IOS_TEAM.
setup_distribution_certificate() {
  [ -z "$IOS_IDENTITY" ] || return 0
  local found identities held
  local name="the Apple Distribution certificate (IOS_DIST_CERTIFICATE_P12_BASE64)"
  import_certificate IOS_DIST_CERTIFICATE_P12_BASE64 IOS_DIST_CERTIFICATE_PASSWORD
  # without -v, so that an expired certificate is found and named
  identities="$(security find-identity -p codesigning "$KEYCHAIN")" || identities=""
  found="$(echo "$identities" | grep "\"Apple Distribution: .*($IOS_TEAM)\"" | head -1)" || true
  if [ -z "$found" ]; then
    # the quoted names only; security lists a valid identity twice
    held="$(echo "$identities" | sed -n 's/^[^"]*\(".*"\)[^"]*$/\1/p' \
      | awk '!seen[$0]++ { printf "%s%s", sep, $0; sep = ", " }')"
    if [ -n "$held" ]; then
      held="it holds $held"
    else
      held="no signing identity was found in it"
    fi
    die "IOS_DIST_CERTIFICATE_P12_BASE64 holds no 'Apple Distribution: … ($IOS_TEAM)' certificate with its private key; $held. Export \"Apple Distribution: <name> ($IOS_TEAM)\" with its private key from Keychain Access, and set both IOS_DIST_CERTIFICATE_P12_BASE64 and IOS_DIST_CERTIFICATE_PASSWORD again."
  fi
  IOS_IDENTITY="$(echo "$found" | awk '{print $2}')"
  check_certificate_expiry "$name" "Apple Distribution" "$IOS_IDENTITY"
  security find-identity -v -p codesigning "$KEYCHAIN" | grep -q "$IOS_IDENTITY" \
    || die "$name is not valid for code signing (revoked, or its issuer is missing)"
  echo "signing identity: $(echo "$found" | sed 's/^[^"]*"//; s/".*$//')"
}

# install_profile SECRET BUNDLE_ID: checks the profile and installs it for this
# run. Sets PROFILE_NAME.
PROFILE_NAME=""
install_profile() {
  local secret="$1" bundle="$2" name uuid expires value key cert dir label i=0 included=0
  local file="$WORK/$2.mobileprovision" plist="$WORK/$2.profile.plist"
  (umask 077; echo "${!secret}" | base64 --decode > "$file") || die "cannot decode $secret"
  security cms -D -i "$file" > "$plist" || die "$secret is not a provisioning profile"
  name="$(plist_value "$plist" Name)" || die "$secret: the profile has no Name"
  uuid="$(plist_value "$plist" UUID)" || die "$secret: the profile has no UUID"
  label="profile '$name' ($secret)"

  value="$(plist_value "$plist" Entitlements:application-identifier)" || value=""
  [ "$value" = "$IOS_TEAM.$bundle" ] \
    || die "$label is for '$value', not '$IOS_TEAM.$bundle'"
  expires="$(plutil -extract ExpirationDate raw -o - "$plist")" || die "$label has no expiry date"
  check_expiry "$label" "$expires"
  if plist_value "$plist" ProvisionedDevices >/dev/null \
      || [ "$(plist_value "$plist" ProvisionsAllDevices)" = true ] \
      || [ "$(plist_value "$plist" Entitlements:get-task-allow)" = true ]; then
    die "$label is not an App Store profile"
  fi
  if [ "$bundle" = "$IOS_APP_ID" ]; then
    for key in $(entitlement_keys); do
      value="$(plist_value "$plist" "Entitlements:$key")" || die "$label lacks the capability $key"
      if [ "$key" = aps-environment ] && [ "$value" != production ]; then
        die "$label has aps-environment '$value', not production"
      fi
    done
  fi
  while cert="$(plutil -extract "DeveloperCertificates.$i" raw -o - "$plist" 2>/dev/null)"; do
    value="$(echo "$cert" | base64 --decode | shasum -a 1 | awk '{print toupper($1)}')"
    [ "$value" != "$IOS_IDENTITY" ] || included=1
    i=$((i + 1))
  done
  [ "$included" -eq 1 ] || die "$label does not include the Apple Distribution certificate"

  # Xcode 16 moved the profile directory; older tools read the first one
  for dir in "$HOME/Library/MobileDevice/Provisioning Profiles" \
             "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"; do
    mkdir -p "$dir"
    [ ! -e "$dir/$uuid.mobileprovision" ] || continue
    INSTALLED_PROFILES[${#INSTALLED_PROFILES[@]}]="$dir/$uuid.mobileprovision"
    cp "$file" "$dir/$uuid.mobileprovision"
  done
  echo "$label: $bundle, expires $expires"
  PROFILE_NAME="$name"
}

# Everything that can be wrong with the signing material, before any long build.
setup_ios_signing() {
  local secret missing=""
  for secret in IOS_DIST_CERTIFICATE_P12_BASE64 IOS_DIST_CERTIFICATE_PASSWORD \
                IOS_APP_PROFILE_BASE64 IOS_ACTIVITY_PROFILE_BASE64; do
    [ -n "${!secret:-}" ] || missing="$missing $secret"
  done
  [ -z "$missing" ] || die "missing iOS signing secrets:$missing"
  IOS_TEAM="$(team_id "$IOS_PROJECT")"
  setup_distribution_certificate
  install_profile IOS_APP_PROFILE_BASE64 "$IOS_APP_ID"
  IOS_APP_PROFILE="$PROFILE_NAME"
  install_profile IOS_ACTIVITY_PROFILE_BASE64 "$IOS_ACTIVITY_ID"
  IOS_ACTIVITY_PROFILE="$PROFILE_NAME"
}

# check_signature BUNDLE BUNDLE_ID: a valid distribution signature whose
# entitlements and embedded profile are for BUNDLE_ID. Leaves them in
# $WORK/signed.plist and $WORK/embedded.plist.
check_signature() {
  local bundle="$1" id="$2" what info
  what="$(basename "$bundle")"
  codesign --verify --strict "$bundle" || die "$what: the signature does not verify"
  info="$(codesign -dvv "$bundle" 2>&1)" || die "$what: not signed"
  case "$info" in
    *"Authority=Apple Distribution"*) ;;
    *) die "$what: not signed with an Apple Distribution certificate";;
  esac
  codesign -d --entitlements - --xml "$bundle" > "$WORK/signed.plist" 2>/dev/null \
    && [ -s "$WORK/signed.plist" ] || die "$what: the signature has no entitlements"
  [ -f "$bundle/embedded.mobileprovision" ] || die "$what: no embedded profile"
  security cms -D -i "$bundle/embedded.mobileprovision" > "$WORK/embedded.plist" \
    || die "$what: cannot read the embedded profile"
  echo "$what signed entitlements:"
  plutil -p "$WORK/signed.plist"
  [ "$(plist_value "$WORK/signed.plist" application-identifier)" = "$IOS_TEAM.$id" ] \
    || die "$what: the signed application-identifier is not $IOS_TEAM.$id"
  [ "$(plist_value "$WORK/embedded.plist" Entitlements:application-identifier)" = "$IOS_TEAM.$id" ] \
    || die "$what: the embedded profile is not for $IOS_TEAM.$id"
  [ "$(plist_value "$WORK/signed.plist" get-task-allow)" != true ] \
    || die "$what: signed for debugging (get-task-allow)"
}

# The app must be signed with every entitlement of the source file. That file
# leaves the push environment to the build configuration; here it is production.
check_ipa() { # ipa
  local unzipped="$WORK/ipa" app appex key expected actual bad=""
  step "Checking the signed app in $(basename "$1")"
  rm -rf "$unzipped"
  mkdir -p "$unzipped"
  unzip -q "$1" -d "$unzipped" || die "cannot unzip $1"
  app="$(find "$unzipped/Payload" -maxdepth 1 -name '*.app' | head -1)"
  [ -n "$app" ] || die "no app in $1"

  check_signature "$app" "$IOS_APP_ID"
  for key in $(entitlement_keys); do
    if [ "$key" = aps-environment ]; then
      expected=production
    else
      expected="$(plist_value "$IOS_ENTITLEMENTS" "$key")"
    fi
    actual="$(plist_value "$WORK/signed.plist" "$key")" || actual=missing
    [ "$actual" = "$expected" ] || bad="$bad $key (signature: $actual)"
    actual="$(plist_value "$WORK/embedded.plist" "Entitlements:$key")" || actual=missing
    if [ "$actual" = missing ] || { [ "$key" = aps-environment ] && [ "$actual" != production ]; }; then
      bad="$bad $key (embedded profile: $actual)"
    fi
  done
  [ -z "$bad" ] || die "the signed app lacks required entitlements:$bad"

  appex="$(find "$app/PlugIns" -maxdepth 1 -name '*.appex' 2>/dev/null | head -1)"
  [ -n "$appex" ] || die "no extension in $(basename "$app")"
  check_signature "$appex" "$IOS_ACTIVITY_ID"
  echo "entitlement check passed"
}

xml_escape() { echo "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }

# Uploads a checked .ipa or .pkg. altool looks for the key as AuthKey_<id>.p8.
upload_build() { # file platform(ios|macos) log_name
  local keys="$WORK/private_keys" log="$DIST/logs/$3.log"
  mkdir -p "$keys"
  (umask 077; cp "$API_KEY" "$keys/AuthKey_${APPLE_API_KEY_ID}.p8")
  step "Uploading $(basename "$1") to TestFlight"
  API_PRIVATE_KEYS_DIR="$keys" run_logged "$3" xcrun altool --upload-app \
    -f "$1" -t "$2" --apiKey "$APPLE_API_KEY_ID" --apiIssuer "$APPLE_API_ISSUER_ID" \
    || die "the TestFlight upload failed; see $log"
  # altool has exited 0 for a rejected upload
  if grep -Eq 'UPLOAD FAILED|Failed to upload|ERROR ITMS' "$log"; then
    die "the TestFlight upload failed; see $log"
  fi
}

build_ios() {
  if [ -z "$API_KEY" ]; then
    echo ""
    echo "SKIP: iOS archive and TestFlight upload: set APPLE_API_KEY_ID, APPLE_API_ISSUER_ID"
    echo "      and APPLE_API_KEY_PATH or APPLE_API_KEY_P8_BASE64."
    return 0
  fi
  local archive="$DIST/DJukeboxiOS-$VERSION.xcarchive" ipa="$DIST/DJukeboxiOS-$VERSION.ipa"
  local options="$WORK/ios-options.plist" export_dir="$WORK/ios-export" exported

  step "Archiving the iOS app $VERSION ($BUILD) for TestFlight"
  rm -rf "$archive" "$ipa" "$export_dir"
  mkdir -p "$DIST/logs"
  # Signed with the targets' Release settings. No signing setting goes here
  # (it would apply to every target) and no -allowProvisioningUpdates, so that
  # no certificate is ever created.
  run_logged ios-archive xcodebuild archive \
    -project "$IOS_PROJECT" \
    -scheme DJukeboxiOS \
    -archivePath "$archive" \
    -destination "generic/platform=iOS" \
    MARKETING_VERSION="$VERSION" \
    CURRENT_PROJECT_VERSION="$BUILD" \
    DJUKEBOX_COMMIT="$COMMIT" \
    DJUKEBOX_COMMIT_DATE="$COMMIT_DATE" \
    DEVELOPMENT_TEAM="$IOS_TEAM" \
    DJUKEBOX_APP_PROFILE="$IOS_APP_PROFILE" \
    DJUKEBOX_ACTIVITY_PROFILE="$IOS_ACTIVITY_PROFILE"

  check_encryption_declaration iOS "$archive"

  cat > "$options" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>app-store-connect</string>
    <key>destination</key>
    <string>export</string>
    <key>teamID</key>
    <string>$IOS_TEAM</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>$IOS_IDENTITY</string>
    <key>provisioningProfiles</key>
    <dict>
        <key>$IOS_APP_ID</key>
        <string>$(xml_escape "$IOS_APP_PROFILE")</string>
        <key>$IOS_ACTIVITY_ID</key>
        <string>$(xml_escape "$IOS_ACTIVITY_PROFILE")</string>
    </dict>
    <key>manageAppVersionAndBuildNumber</key>
    <false/>
</dict>
</plist>
EOF
  step "Exporting the iOS app"
  run_logged ios-export xcodebuild -exportArchive \
    -archivePath "$archive" \
    -exportPath "$export_dir" \
    -exportOptionsPlist "$options" \
    || die "iOS App Store export failed; see $DIST/logs/ios-export.log"
  exported="$(find "$export_dir" -maxdepth 1 -name '*.ipa' | head -1)"
  [ -n "$exported" ] || die "no .ipa was exported"
  cp "$exported" "$ipa"

  check_ipa "$ipa"

  if [ "${DRY_RUN:-false}" = true ]; then
    echo "wrote $archive and $ipa (TestFlight upload skipped)"
  else
    upload_build "$ipa" ios ios-upload
    echo "wrote $archive and $ipa, and uploaded it to TestFlight"
  fi
}

# ── Mac App Store ─────────────────────────────────────────────────────────────
MAC_APP_ID=com.brianm998.djukebox.mac
MAC_ENTITLEMENTS="$ROOT/mac_client/DJukeboxMac/DJukeboxMac/DJukeboxMac.entitlements"
MAC_INSTALLER_IDENTITY=""
MAC_APP_PROFILE=""

setup_mac_installer_certificate() {
  local identities found common
  local name="the Mac Installer Distribution certificate (MAC_INSTALLER_DIST_CERTIFICATE_P12_BASE64)"
  import_certificate MAC_INSTALLER_DIST_CERTIFICATE_P12_BASE64 \
    MAC_INSTALLER_DIST_CERTIFICATE_PASSWORD -T /usr/bin/productbuild
  # an installer certificate is not a code signing identity: no -p codesigning
  identities="$(security find-identity "$KEYCHAIN")" || identities=""
  found="$(echo "$identities" \
    | grep -E "\"(3rd Party Mac Developer Installer|Mac Installer Distribution): .*\($IOS_TEAM\)\"" \
    | head -1)" || true
  [ -n "$found" ] \
    || die "MAC_INSTALLER_DIST_CERTIFICATE_P12_BASE64 holds no '3rd Party Mac Developer Installer: … ($IOS_TEAM)' certificate with its private key. Export the Mac Installer Distribution certificate of team $IOS_TEAM with its private key from Keychain Access, and set both MAC_INSTALLER_DIST_CERTIFICATE_P12_BASE64 and MAC_INSTALLER_DIST_CERTIFICATE_PASSWORD again."
  MAC_INSTALLER_IDENTITY="$(echo "$found" | awk '{print $2}')"
  common="$(echo "$found" | sed 's/^[^"]*"//; s/".*$//')"
  check_certificate_expiry "$name" "$common" "$MAC_INSTALLER_IDENTITY"
  security find-identity -v "$KEYCHAIN" | grep -q "$MAC_INSTALLER_IDENTITY" \
    || die "$name is not valid (revoked, or its issuer is missing)"
  echo "installer identity: $common"
}

# Checks the Mac App Store profile and installs it for this run. A Mac profile
# names its entitlements differently from an iOS one. Sets MAC_APP_PROFILE.
install_mac_profile() {
  local secret=MAC_APP_PROFILE_BASE64 name uuid expires value cert dir label i=0 included=0
  local file="$WORK/mac.provisionprofile" plist="$WORK/mac.profile.plist"
  (umask 077; echo "${!secret}" | base64 --decode > "$file") || die "cannot decode $secret"
  security cms -D -i "$file" > "$plist" || die "$secret is not a provisioning profile"
  name="$(plist_value "$plist" Name)" || die "$secret: the profile has no Name"
  uuid="$(plist_value "$plist" UUID)" || die "$secret: the profile has no UUID"
  label="profile '$name' ($secret)"

  value="$(plist_value "$plist" Platform)" || value=""
  case "$value" in
    *OSX*) ;;
    *) die "$label is not a macOS profile";;
  esac
  value="$(plist_value "$plist" Entitlements:com.apple.application-identifier)" || value=""
  [ "$value" = "$IOS_TEAM.$MAC_APP_ID" ] \
    || die "$label is for '$value', not '$IOS_TEAM.$MAC_APP_ID'"
  expires="$(plutil -extract ExpirationDate raw -o - "$plist")" || die "$label has no expiry date"
  check_expiry "$label" "$expires"
  if plist_value "$plist" ProvisionedDevices >/dev/null \
      || [ "$(plist_value "$plist" ProvisionsAllDevices)" = true ] \
      || [ "$(plist_value "$plist" Entitlements:com.apple.security.get-task-allow)" = true ]; then
    die "$label is not a Mac App Store profile"
  fi
  while cert="$(plutil -extract "DeveloperCertificates.$i" raw -o - "$plist" 2>/dev/null)"; do
    value="$(echo "$cert" | base64 --decode | shasum -a 1 | awk '{print toupper($1)}')"
    [ "$value" != "$IOS_IDENTITY" ] || included=1
    i=$((i + 1))
  done
  [ "$included" -eq 1 ] || die "$label does not include the Apple Distribution certificate"

  for dir in "$HOME/Library/MobileDevice/Provisioning Profiles" \
             "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"; do
    mkdir -p "$dir"
    [ ! -e "$dir/$uuid.provisionprofile" ] || continue
    INSTALLED_PROFILES[${#INSTALLED_PROFILES[@]}]="$dir/$uuid.provisionprofile"
    cp "$file" "$dir/$uuid.provisionprofile"
  done
  echo "$label: $MAC_APP_ID, expires $expires"
  MAC_APP_PROFILE="$name"
}

# Everything that can be wrong with the signing material, before any long build.
setup_mac_appstore_signing() {
  local secret missing=""
  load_api_key || die "uploading the Mac App Store build needs APPLE_API_KEY_ID, APPLE_API_ISSUER_ID and APPLE_API_KEY_PATH or APPLE_API_KEY_P8_BASE64"
  for secret in IOS_DIST_CERTIFICATE_P12_BASE64 IOS_DIST_CERTIFICATE_PASSWORD \
                MAC_APP_PROFILE_BASE64 MAC_INSTALLER_DIST_CERTIFICATE_P12_BASE64 \
                MAC_INSTALLER_DIST_CERTIFICATE_PASSWORD; do
    [ -n "${!secret:-}" ] || missing="$missing $secret"
  done
  [ -z "$missing" ] || die "missing Mac App Store signing secrets:$missing"
  IOS_TEAM="$(team_id "$MAC_PROJECT")"
  setup_distribution_certificate
  setup_mac_installer_certificate
  install_mac_profile
}

# The app inside the package must be signed for distribution, with every
# entitlement of DJukeboxMac.entitlements.
check_pkg() { # pkg
  local expanded="$WORK/pkg" app info key expected actual bad=""
  step "Checking the signed app in $(basename "$1")"
  rm -rf "$expanded"
  pkgutil --expand-full "$1" "$expanded" || die "cannot expand $1"
  app="$(find "$expanded" -type d -name DJukebox.app | head -1)"
  [ -n "$app" ] || die "no DJukebox.app in $1"

  codesign --verify --strict "$app" || die "DJukebox.app: the signature does not verify"
  info="$(codesign -dvv "$app" 2>&1)" || die "DJukebox.app: not signed"
  case "$info" in
    *"Authority=Apple Distribution"*) ;;
    *) die "DJukebox.app: not signed with an Apple Distribution certificate";;
  esac
  codesign -d --entitlements - --xml "$app" > "$WORK/signed.plist" 2>/dev/null \
    && [ -s "$WORK/signed.plist" ] || die "DJukebox.app: the signature has no entitlements"
  [ -f "$app/Contents/embedded.provisionprofile" ] || die "DJukebox.app: no embedded profile"
  security cms -D -i "$app/Contents/embedded.provisionprofile" > "$WORK/embedded.plist" \
    || die "DJukebox.app: cannot read the embedded profile"
  echo "DJukebox.app signed entitlements:"
  plutil -p "$WORK/signed.plist"

  for key in $(entitlement_keys "$MAC_ENTITLEMENTS"); do
    expected="$(plist_value "$MAC_ENTITLEMENTS" "$key")"
    actual="$(plist_value "$WORK/signed.plist" "$key")" || actual=missing
    [ "$actual" = "$expected" ] || bad="$bad $key (signature: $actual)"
  done
  [ -z "$bad" ] || die "the signed app lacks required entitlements:$bad"
  [ "$(plist_value "$WORK/signed.plist" com.apple.application-identifier)" = "$IOS_TEAM.$MAC_APP_ID" ] \
    || die "DJukebox.app: the signed application-identifier is not $IOS_TEAM.$MAC_APP_ID"
  [ "$(plist_value "$WORK/embedded.plist" Entitlements:com.apple.application-identifier)" = "$IOS_TEAM.$MAC_APP_ID" ] \
    || die "DJukebox.app: the embedded profile is not for $IOS_TEAM.$MAC_APP_ID"
  if [ "$(plist_value "$WORK/signed.plist" com.apple.security.get-task-allow)" = true ] \
      || [ "$(plist_value "$WORK/signed.plist" get-task-allow)" = true ]; then
    die "DJukebox.app: signed for debugging (get-task-allow)"
  fi
  echo "entitlement check passed"
}

build_mac_appstore() {
  local archive="$DIST/DJukeboxMac-AppStore-$VERSION.xcarchive" export_dir="$DIST/DJukeboxMac-AppStore-$VERSION"
  local options="$WORK/mac-appstore-options.plist" pkg

  step "Archiving the macOS app $VERSION ($BUILD) for TestFlight"
  rm -rf "$archive" "$export_dir"
  mkdir -p "$DIST/logs"
  # No -allowProvisioningUpdates, so that no certificate is ever created. The
  # profile is named through a variable only the app target reads: a profile
  # setting on the command line would also reach the package targets.
  run_logged mac-appstore-archive xcodebuild archive \
    -project "$MAC_PROJECT" \
    -scheme DJukebox \
    -archivePath "$archive" \
    -destination "generic/platform=macOS" \
    MARKETING_VERSION="$VERSION" \
    CURRENT_PROJECT_VERSION="$BUILD" \
    DJUKEBOX_COMMIT="$COMMIT" \
    DJUKEBOX_COMMIT_DATE="$COMMIT_DATE" \
    CODE_SIGN_STYLE=Manual \
    CODE_SIGN_IDENTITY="$IOS_IDENTITY" \
    DEVELOPMENT_TEAM="$IOS_TEAM" \
    DJUKEBOX_MAC_PROFILE="$MAC_APP_PROFILE"

  check_encryption_declaration macOS "$archive"

  cat > "$options" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>app-store-connect</string>
    <key>destination</key>
    <string>export</string>
    <key>teamID</key>
    <string>$IOS_TEAM</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>$IOS_IDENTITY</string>
    <key>installerSigningCertificate</key>
    <string>$MAC_INSTALLER_IDENTITY</string>
    <key>provisioningProfiles</key>
    <dict>
        <key>$MAC_APP_ID</key>
        <string>$(xml_escape "$MAC_APP_PROFILE")</string>
    </dict>
    <key>manageAppVersionAndBuildNumber</key>
    <false/>
</dict>
</plist>
EOF
  step "Exporting the macOS app"
  run_logged mac-appstore-export xcodebuild -exportArchive \
    -archivePath "$archive" \
    -exportPath "$export_dir" \
    -exportOptionsPlist "$options" \
    || die "macOS App Store export failed; see $DIST/logs/mac-appstore-export.log"
  pkg="$(find "$export_dir" -maxdepth 1 -name '*.pkg' | head -1)"
  [ -n "$pkg" ] || die "no .pkg was exported"

  check_pkg "$pkg"

  if [ "${DRY_RUN:-false}" = true ]; then
    echo "wrote $archive and $pkg (TestFlight upload skipped)"
  else
    upload_build "$pkg" macos mac-appstore-upload
    echo "wrote $archive and $pkg, and uploaded it to TestFlight"
  fi
}

# credentials are checked before any long build starts
if [ "$DO_MAC" -eq 1 ] || { [ "$DO_SERVER" -eq 1 ] && [ "$UNSIGNED" -eq 0 ]; }; then
  need_developer_id
fi
# plain if blocks: calling these from an && list would switch off set -e in them
if [ "$DO_IOS" -eq 1 ]; then
  if load_api_key; then setup_ios_signing; fi
fi
if [ "$DO_MAC_APPSTORE" -eq 1 ]; then setup_mac_appstore_signing; fi
if [ "$DO_SERVER" -eq 1 ]; then build_server; fi
if [ "$DO_MAC" -eq 1 ]; then build_mac; fi
if [ "$DO_IOS" -eq 1 ]; then build_ios; fi
if [ "$DO_MAC_APPSTORE" -eq 1 ]; then build_mac_appstore; fi

step "Done: $DIST"
