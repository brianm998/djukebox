#!/bin/bash
# The macOS App Store release signs manually with the distribution certificates
# and the Mac App Store profile, so that no certificate is created, and checks
# the signed app before uploading the .pkg. Apple's tools are stubbed: no
# credentials, Xcode build, keychain change or upload.
set -euo pipefail
cd "$(dirname "$0")/../../.."

fail() { echo "appstore: $*" >&2; exit 1; }
for plist in ios_client/DJukeboxiOS/DJukeboxiOS/Info.plist mac_client/DJukeboxMac/DJukeboxMac/Info.plist; do
    value="$(plutil -extract ITSAppUsesNonExemptEncryption xml1 -o - "$plist")" || fail "$plist: no key"
    case "$value" in *"<false/>"*) ;; *) fail "$plist: not the boolean false";; esac
done

ruby <<'RUBY'
# encoding: utf-8
require "./scripts/tests/release/lib"
require "digest"

# release_darwin.sh prints UTF-8; under LANG=C its output would be read as US-ASCII.
Encoding.default_external = Encoding::UTF_8

TEAM = "G3L75S65V9"
APP = "com.brianm998.djukebox.mac"
CERT = "stub distribution certificate"
SHA = Digest::SHA1.hexdigest(CERT).upcase
INSTALLER_SHA = Digest::SHA1.hexdigest("stub installer certificate").upcase
REQUIRED = %w[com.apple.security.app-sandbox com.apple.security.network.client
              com.apple.security.files.user-selected.read-only]
SECRETS = %w[IOS_DIST_CERTIFICATE_P12_BASE64 IOS_DIST_CERTIFICATE_PASSWORD MAC_APP_PROFILE_BASE64
             MAC_INSTALLER_DIST_CERTIFICATE_P12_BASE64 MAC_INSTALLER_DIST_CERTIFICATE_PASSWORD]

# ── The project ─────────────────────────────────────────────────────────────
project = File.read("mac_client/DJukeboxMac/DJukeboxMac.xcodeproj/project.pbxproj")
release_config = project.scan(/\t\t\w+ \/\* Release \*\/ = \{(.*?)name = Release;/m).flatten
                        .find { |body| body.include?("PRODUCT_BUNDLE_IDENTIFIER") }
check(release_config&.include?(%(PROVISIONING_PROFILE_SPECIFIER = "$(DJUKEBOX_MAC_PROFILE)";)),
      "the app target's Release configuration must take the profile from DJUKEBOX_MAC_PROFILE")
source = File.read("mac_client/DJukeboxMac/DJukeboxMac/DJukeboxMac.entitlements")
check(source.scan(%r{<key>(.*?)</key>}).flatten.sort == REQUIRED.sort, "the Mac entitlements changed")

def entitlements
  { "com.apple.application-identifier" => "#{TEAM}.#{APP}" }.merge(REQUIRED.to_h { |key| [key, true] })
end

def profile(days: 300, id: "#{TEAM}.#{APP}", cert: CERT, extra: {})
  { "Name" => "Mac Store & co", "UUID" => "uuid-mac", "Platform" => ["OSX"],
    "ExpirationDate" => Time.now + days * 86_400,
    "Entitlements" => { "com.apple.application-identifier" => id },
    "DeveloperCertificates" => ["data:#{Base64.strict_encode64(cert)}"] }.merge(extra)
end

# ── The script, against stubbed Apple tools ─────────────────────────────────
STUBS = {
  "security" => <<~'SH',
    #!/bin/bash
    echo "$*" >> "$FIX/security.log"
    case "$1" in
      list-keychains) [ "$4" = -s ] || echo '    "/stub/login.keychain-db"';;
      find-identity)
        case "$*" in
          *codesigning*) echo "  1) $STUB_SHA \"Apple Distribution: Stub (G3L75S65V9)\"";;
          *) if [ -n "${STUB_INSTALLERS+set}" ]; then
               printf '%s\n' "$STUB_INSTALLERS"
             else
               echo "  1) $STUB_INSTALLER_SHA \"3rd Party Mac Developer Installer: Stub (G3L75S65V9)\""
             fi;;
        esac;;
      find-certificate)
        case "$4" in
          "Apple Distribution") echo "SHA-1 hash: $STUB_SHA"; end="$CERT_END";;
          *) echo "SHA-1 hash: $STUB_INSTALLER_SHA"; end="$INSTALLER_END";;
        esac
        printf -- '-----BEGIN CERTIFICATE-----\n%s\n-----END CERTIFICATE-----\n' "$end";;
      cms) cat "$4";;
    esac
  SH
  "openssl" => <<~'SH',
    #!/bin/bash
    for pem; do :; done
    echo "notAfter=$(sed -n 2p "$pem")"
  SH
  "codesign" => <<~'SH',
    #!/bin/bash
    for bundle; do :; done
    case "$1" in
      -dvv) echo "Authority=${STUB_AUTHORITY:-Apple Distribution: Stub (G3L75S65V9)}" >&2;;
      -d) cat "$bundle/signed.plist";;
    esac
  SH
  "pkgutil" => <<~'SH',
    #!/bin/bash
    [ "$1" = --expand-full ] && cp -R "$FIX/pkg" "$3"
  SH
  "git" => "#!/bin/bash\n",
  "xcrun" => <<~'SH'
    #!/bin/bash
    echo "$*" >> "$FIX/upload.log"
    [ -f "$API_PRIVATE_KEYS_DIR/AuthKey_test-key.p8" ] || exit 1
    [ -z "${STUB_UPLOAD_OUTPUT:-}" ] || echo "$STUB_UPLOAD_OUTPUT"
  SH
}

# Runs release_darwin.sh --mac-appstore in a fresh directory and returns what happened.
def release(env: {}, stored: profile, signed: entitlements, info: "<false/>")
  Dir.mktmpdir do |dir|
    fix, bin, home, dist = %w[fix bin home dist].map { |name| File.join(dir, name) }
    [fix, bin, home].each { |path| FileUtils.mkdir_p(path) }
    STUBS.each { |name, body| install_stub(bin, name, body) }
    FileUtils.cp(XCODEBUILD_STUB, bin)
    key = info && "<key>ITSAppUsesNonExemptEncryption</key>#{info}"
    File.write(File.join(fix, "Info.plist"), %(<plist version="1.0"><dict>#{key}</dict></plist>))
    app = File.join(fix, "pkg/app.pkg/Payload/DJukebox.app")
    FileUtils.mkdir_p(File.join(app, "Contents"))
    File.write(File.join(app, "signed.plist"), plist(signed))
    File.write(File.join(app, "Contents/embedded.provisionprofile"), plist(stored))
    end_date = (Time.now + 300 * 86_400).utc.strftime("%b %e %H:%M:%S %Y GMT")
    defaults = {
      "PATH" => "#{bin}:#{ENV.fetch('PATH')}", "HOME" => home, "FIX" => fix,
      "STUB_SHA" => SHA, "STUB_INSTALLER_SHA" => INSTALLER_SHA,
      "XCODE_CALLS" => File.join(fix, "xcodebuild.log"), "XCODE_OPTIONS" => File.join(fix, "options.plist"),
      "STUB_INFO_PLIST" => File.join(fix, "Info.plist"), "STUB_PKG" => "true",
      "STUB_INSTALLED" => File.join(fix, "installed"),
      "CERT_END" => end_date, "INSTALLER_END" => end_date,
      "APPLE_API_KEY_ID" => "test-key", "APPLE_API_ISSUER_ID" => "test-issuer",
      "APPLE_API_KEY_PATH" => nil, "APPLE_API_KEY_P8_BASE64" => Base64.strict_encode64("key"),
      "APPLE_TEAM_ID" => TEAM, "APPLE_CERTIFICATE_P12_BASE64" => nil, "KEYCHAIN_PASSWORD" => nil,
      "IOS_DIST_CERTIFICATE_P12_BASE64" => Base64.strict_encode64("p12"),
      "IOS_DIST_CERTIFICATE_PASSWORD" => "secret",
      "MAC_APP_PROFILE_BASE64" => Base64.strict_encode64(plist(stored)),
      "MAC_INSTALLER_DIST_CERTIFICATE_P12_BASE64" => Base64.strict_encode64("installer-p12"),
      "MAC_INSTALLER_DIST_CERTIFICATE_PASSWORD" => "installer-secret",
      "VERSION" => "9.8.7", "BUILD_NUMBER" => "42", "DRY_RUN" => "false"
    }
    output, status = Open3.capture2e(defaults.merge(env), "./release_darwin.sh", "--mac-appstore", "--dist", dist)
    read = ->(name) { File.exist?(File.join(fix, name)) ? File.read(File.join(fix, name)) : "" }
    options = File.join(fix, "options.plist")
    { output: output, ok: status.success?, calls: xcode_calls(File.join(fix, "xcodebuild.log")),
      upload: read.("upload.log"), security: read.("security.log"), installed: read.("installed"), dist: dist,
      left: Dir.glob(File.join(home, "**/*.provisionprofile")),
      pkg: File.exist?(File.join(dist, "DJukeboxMac-AppStore-9.8.7/DJukebox.pkg")),
      options: File.exist?(options) &&
               JSON.parse(Open3.capture2("plutil", "-convert", "json", "-o", "-", options)[0]) }
  end
end

def fails(result, *words)
  check(!result[:ok] && words.all? { |word| result[:output].include?(word) } && result[:upload].empty?,
        "expected a failure mentioning #{words}: #{result[:output]}")
end

# a failure that must come before anything is built
def fails_early(result, *words)
  fails(result, *words)
  check(result[:calls].empty?, "#{words} must stop before the archive")
end

%w[true false].each do |dry_run|
  run = release(env: { "DRY_RUN" => dry_run })
  check(run[:ok] && run[:pkg] && run[:output].include?("entitlement check passed"),
        "release failed (dry run #{dry_run}): #{run[:output]}")
  if dry_run == "true"
    check(run[:upload].empty?, "a dry run uploaded")
  else
    check(run[:upload].include?("altool --upload-app") && run[:upload].include?("DJukeboxMac-AppStore-9.8.7/DJukebox.pkg") &&
          run[:upload].include?("-t macos") && run[:upload].include?("--apiKey test-key"),
          "must upload the checked .pkg: #{run[:upload]}")
  end

  # no argument of any xcodebuild call can create or revoke a certificate
  check(run[:calls].map(&:first) == %w[archive -exportArchive], "expected archive and export: #{run[:output]}")
  run[:calls].flatten.each do |arg|
    check(!arg.start_with?("-allowProvisioning") && !arg.start_with?("-authentication") &&
          arg != "CODE_SIGN_STYLE=Automatic" && !arg.start_with?("PROVISIONING_PROFILE"),
          "xcodebuild argument #{arg}")
  end
  archive, export = run[:calls]
  check(archive.include?("generic/platform=macOS") && archive[archive.index("-scheme") + 1] == "DJukebox" &&
        (["MARKETING_VERSION=9.8.7", "CURRENT_PROJECT_VERSION=42", "CODE_SIGN_STYLE=Manual",
          "CODE_SIGN_IDENTITY=#{SHA}", "DEVELOPMENT_TEAM=#{TEAM}", "DJUKEBOX_MAC_PROFILE=Mac Store & co"] - archive).empty?,
        "archive arguments: #{archive}")
  check(%w[DJUKEBOX_COMMIT= DJUKEBOX_COMMIT_DATE=].all? { |key| archive.any? { |a| a.start_with?(key) } },
        "archive must stamp the commit and its date")
  check(export.include?(File.join(run[:dist], "DJukeboxMac-AppStore-9.8.7.xcarchive")), "unexpected archive path")
  check(run[:options] == { "method" => "app-store-connect", "destination" => "export", "teamID" => TEAM,
                           "signingStyle" => "manual", "signingCertificate" => SHA,
                           "installerSigningCertificate" => INSTALLER_SHA,
                           "provisioningProfiles" => { APP => "Mac Store & co" },
                           "manageAppVersionAndBuildNumber" => false },
        "unexpected export options: #{run[:options]}")
  check(run[:installed].lines.size == 2 && run[:left].empty?, "profile not installed and removed")
  check(run[:security].include?("-T /usr/bin/productbuild") && run[:security].include?("delete-keychain"),
        "the installer key must be usable by productbuild, and the keychain deleted")
end

SECRETS.each do |name|
  fails_early(release(env: { name => "" }), "missing Mac App Store signing secrets", name)
end
fails_early(release(env: { "APPLE_API_KEY_ID" => "" }), "APPLE_API_KEY_ID")

stamp = ->(days) { (Time.now + days * 86_400).utc.strftime("%b %e %H:%M:%S %Y GMT") }
{ "CERT_END" => "IOS_DIST_CERTIFICATE_P12_BASE64",
  "INSTALLER_END" => "MAC_INSTALLER_DIST_CERTIFICATE_P12_BASE64" }.each do |variable, secret|
  fails_early(release(env: { variable => stamp.(-1) }), secret, "expired")
end
["", "  1) #{SHA} \"3rd Party Mac Developer Installer: Other (OTHERTEAM1)\""].each do |identities|
  fails_early(release(env: { "STUB_INSTALLERS" => identities }), "MAC_INSTALLER_DIST_CERTIFICATE_P12_BASE64 holds no")
end

{ "expired" => profile(days: -1),
  "#{TEAM}.other" => profile(id: "#{TEAM}.other"),
  "does not include" => profile(cert: "another"),
  "not a Mac App Store profile" => profile(extra: { "ProvisionedDevices" => ["x"] }),
  "not a macOS profile" => profile(extra: { "Platform" => ["iOS"] }) }.each do |message, stored|
  fails_early(release(stored: stored), "MAC_APP_PROFILE_BASE64", message)
end

# every entitlement of the source file, missing or false in the signed app
REQUIRED.each do |key|
  fails(release(signed: entitlements.reject { |name, _| name == key }), "lacks required entitlements", key)
  fails(release(signed: entitlements.merge(key => false)), "lacks required entitlements", key)
end
fails(release(signed: entitlements.merge("com.apple.application-identifier" => "#{TEAM}.other")),
      "application-identifier")
fails(release(signed: entitlements.merge("com.apple.security.get-task-allow" => true)), "get-task-allow")
fails(release(env: { "STUB_AUTHORITY" => "Apple Development: Stub" }), "not signed with an Apple Distribution")

["", "<true/>", "<string>false</string>"].each do |value|
  run = release(info: value.empty? ? nil : value)
  fails(run, "ITSAppUsesNonExemptEncryption must be the boolean false")
  check(run[:calls].map(&:first) == %w[archive], "'#{value}' went on to export")
end

fails(release(env: { "FAIL_EXPORT" => "true" }), "macOS App Store export failed")

run = release(env: { "STUB_UPLOAD_OUTPUT" => "UPLOAD FAILED with 1 error" })
check(!run[:ok] && run[:output].include?("the TestFlight upload failed"), "a rejected upload passed: #{run[:output]}")
RUBY
