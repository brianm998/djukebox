#!/bin/bash
# The iOS release signs with the distribution certificate and App Store profiles,
# and checks the signed .ipa before uploading it. Apple's tools are stubbed: no
# credentials, Xcode build, keychain change or upload.
set -euo pipefail
cd "$(dirname "$0")/../.."

ruby <<'RUBY'
require "base64"
require "digest"
require "json"
require "open3"
require "tmpdir"
require "fileutils"
require "yaml"

def check(condition, message)
  abort "s3639: #{message}" unless condition
end

TEAM = "G3L75S65V9"
APP = "com.brianm998.djukebox.mac"
EXT = "#{APP}.LiveActivity"
CERT = "stub distribution certificate"
SHA = Digest::SHA1.hexdigest(CERT).upcase
SIRI = "com.apple.developer.siri"
CARPLAY = "com.apple.developer.carplay-audio"
REQUIRED = ["aps-environment", CARPLAY, SIRI]
SECRETS = %w[IOS_DIST_CERTIFICATE_P12_BASE64 IOS_DIST_CERTIFICATE_PASSWORD
             IOS_APP_PROFILE_BASE64 IOS_ACTIVITY_PROFILE_BASE64]

def xml(value)
  case value
  when Hash then "<dict>#{value.map { |k, v| "<key>#{k}</key>#{xml(v)}" }.join}</dict>"
  when Array then "<array>#{value.map { |v| xml(v) }.join}</array>"
  when true, false then "<#{value}/>"
  when Time then "<date>#{value.utc.strftime('%Y-%m-%dT%H:%M:%SZ')}</date>"
  else value.start_with?("data:") ? "<data>#{value[5..]}</data>" : "<string>#{value.gsub('&', '&amp;')}</string>"
  end
end

def plist(value)
  %(<?xml version="1.0" encoding="UTF-8"?><plist version="1.0">#{xml(value)}</plist>)
end

def entitlements(bundle, aps: "production")
  base = { "application-identifier" => "#{TEAM}.#{bundle}", "get-task-allow" => false }
  return base unless bundle == APP
  base.merge("aps-environment" => aps, CARPLAY => true, SIRI => true)
end

def profile(bundle, days: 300, rights: entitlements(bundle), cert: CERT, extra: {})
  { "Name" => "Store #{bundle} & co", "UUID" => "uuid-#{bundle}",
    "ExpirationDate" => Time.now + days * 86_400, "Entitlements" => rights,
    "DeveloperCertificates" => ["data:#{Base64.strict_encode64(cert)}"] }.merge(extra)
end

# ── The project and workflow ────────────────────────────────────────────────
project = File.read("ios_client/DJukeboxiOS/DJukeboxiOS.xcodeproj/project.pbxproj")
configs = project.scan(/\t\t\w+ \/\* (Debug|Release) \*\/ = \{(.*?)name = \1;/m)
targets = configs.select { |_, body| body.include?("PRODUCT_BUNDLE_IDENTIFIER") }
check(targets.size == 4, "expected two configurations for each of the two targets")
targets.each do |name, body|
  extension = body.include?("#{EXT};")
  if name == "Debug"
    check(body.include?("CODE_SIGN_STYLE = Automatic;") && !body.include?("PROVISIONING_PROFILE"),
          "Debug must stay on automatic signing")
    check(extension || body.include?("APS_ENVIRONMENT = development;"), "Debug push environment")
  else
    variable = extension ? "DJUKEBOX_ACTIVITY_PROFILE" : "DJUKEBOX_APP_PROFILE"
    check(body.include?("CODE_SIGN_STYLE = Manual;") && body.include?('CODE_SIGN_IDENTITY = "Apple Distribution";') &&
          body.include?(%(PROVISIONING_PROFILE_SPECIFIER = "$(#{variable})";)), "Release signing of #{variable}")
    check(extension || body.include?("APS_ENVIRONMENT = production;"), "Release push environment")
  end
end
source = File.read("ios_client/DJukeboxiOS/DJukeboxiOS/DJukeboxiOS.entitlements")
check(source.scan(/<key>(.*?)<\/key>/).flatten.sort == REQUIRED.sort, "unexpected source entitlements")
check(source.include?("<string>$(APS_ENVIRONMENT)</string>"), "push environment must follow the configuration")

steps = YAML.load_file(".github/workflows/release.yml").dig("jobs", "ios-app", "steps")
gate = steps.find { |step| step["id"] == "secrets" }
release = steps.find { |step| step["name"] == "Archive for TestFlight" }
SECRETS.each do |name|
  check(release.dig("env", name) == "${{ secrets.#{name} }}", "workflow does not pass #{name}")
  check(File.read(".mason/release.toml").include?(%({ name = "#{name}", scope = "repo" })), "#{name} undeclared")
end
Dir.mktmpdir do |dir|
  env = gate.fetch("env").keys.to_h { |key| [key, "x"] }.merge("GITHUB_OUTPUT" => File.join(dir, "out"))
  SECRETS.each do |name|
    output, status = Open3.capture2e(env.merge(name => ""), "bash", "-eo", "pipefail", "-c", gate.fetch("run"))
    check(!status.success? && output.include?(name), "the job must fail naming #{name}: #{output}")
  end
end

# ── The script, against stubbed Apple tools ─────────────────────────────────
STUBS = {
  "security" => <<~'SH',
    #!/bin/bash
    echo "$*" >> "$FIX/security.log"
    case "$1" in
      list-keychains) [ "$4" = -s ] || echo '    "/stub/login.keychain-db"';;
      find-identity)
        if [ -n "${STUB_IDENTITIES+set}" ]; then
          printf '%s\n' "$STUB_IDENTITIES"
        else
          echo "  1) $STUB_SHA \"Apple Distribution: Stub (G3L75S65V9)\""
        fi;;
      find-certificate)
        echo "SHA-1 hash: $STUB_SHA"
        printf -- '-----BEGIN CERTIFICATE-----\nstub\n-----END CERTIFICATE-----\n';;
      cms) cat "$4";;
    esac
  SH
  "openssl" => <<~'SH',
    #!/bin/bash
    echo "notAfter=$CERT_END"
  SH
  "codesign" => <<~'SH',
    #!/bin/bash
    for bundle; do :; done
    case "$1" in
      -dvv) echo "Authority=Apple Distribution: Stub (G3L75S65V9)" >&2;;
      -d) cat "$bundle/signed.plist";;
    esac
  SH
  "xcodebuild" => <<~'SH',
    #!/bin/bash
    printf '%s\n' "$@" >> "$FIX/xcodebuild.log"
    mode="$1"
    while [ $# -gt 0 ]; do
      case "$1" in
        -archivePath) archive="$2";;
        -exportPath) out="$2";;
        -exportOptionsPlist) cp "$2" "$FIX/options.plist";;
      esac
      shift
    done
    if [ "$mode" = archive ]; then
      find "$HOME/Library" -name '*.mobileprovision' > "$FIX/installed"
      mkdir -p "$archive/Products/Applications/Stub.app"
      cp "$FIX/Info.plist" "$archive/Products/Applications/Stub.app/Info.plist"
    else
      mkdir -p "$out"
      (cd "$FIX/ipa" && zip -qr "$out/DJukebox.ipa" Payload)
    fi
  SH
  "xcrun" => <<~'SH'
    #!/bin/bash
    echo "$*" >> "$FIX/upload.log"
    [ -f "$API_PRIVATE_KEYS_DIR/AuthKey_test-key.p8" ] || exit 1
  SH
}

# Runs release_darwin.sh --ios in a fresh directory and returns what happened.
def release(env: {}, profiles: {}, signed: {}, info: false, keep: nil)
  Dir.mktmpdir do |dir|
    fix = File.join(dir, "fix")
    bin = File.join(dir, "bin")
    home = File.join(dir, "home")
    dist = File.join(dir, "dist")
    [fix, bin, home].each { |path| FileUtils.mkdir_p(path) }
    STUBS.each do |name, body|
      File.write(File.join(bin, name), body)
      File.chmod(0755, File.join(bin, name))
    end
    File.write(File.join(fix, "Info.plist"), plist("ITSAppUsesNonExemptEncryption" => info))
    stored = { APP => profile(APP), EXT => profile(EXT) }.merge(profiles)
    app = File.join(fix, "ipa/Payload/DJukebox.app")
    { APP => app, EXT => File.join(app, "PlugIns/DJukeboxLiveActivity.appex") }.each do |bundle, path|
      FileUtils.mkdir_p(path)
      File.write(File.join(path, "signed.plist"), plist(signed.fetch(bundle, entitlements(bundle))))
      File.write(File.join(path, "embedded.mobileprovision"), plist(stored[bundle]))
    end
    if keep
      path = File.join(home, "Library/MobileDevice/Provisioning Profiles/#{keep}.mobileprovision")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "already here")
    end
    defaults = {
      "PATH" => "#{bin}:#{ENV.fetch('PATH')}", "HOME" => home, "FIX" => fix, "STUB_SHA" => SHA,
      "CERT_END" => (Time.now + 300 * 86_400).utc.strftime("%b %e %H:%M:%S %Y GMT"),
      "APPLE_API_KEY_ID" => "test-key", "APPLE_API_ISSUER_ID" => "test-issuer",
      "APPLE_API_KEY_PATH" => nil, "APPLE_API_KEY_P8_BASE64" => Base64.strict_encode64("key"),
      "APPLE_TEAM_ID" => TEAM, "APPLE_CERTIFICATE_P12_BASE64" => nil, "KEYCHAIN_PASSWORD" => nil,
      "IOS_DIST_CERTIFICATE_P12_BASE64" => Base64.strict_encode64("p12"),
      "IOS_DIST_CERTIFICATE_PASSWORD" => "secret",
      "IOS_APP_PROFILE_BASE64" => Base64.strict_encode64(plist(stored[APP])),
      "IOS_ACTIVITY_PROFILE_BASE64" => Base64.strict_encode64(plist(stored[EXT])),
      "VERSION" => "9.8.7", "BUILD_NUMBER" => "42", "DRY_RUN" => "false"
    }
    output, status = Open3.capture2e(defaults.merge(env), "./release_darwin.sh", "--ios", "--dist", dist)
    read = ->(name) { File.exist?(File.join(fix, name)) ? File.read(File.join(fix, name)) : "" }
    left = Dir.glob(File.join(home, "**/*.mobileprovision")).map { |path| File.basename(path, ".mobileprovision") }
    { output: output, ok: status.success?, xcode: read.("xcodebuild.log"), upload: read.("upload.log"),
      security: read.("security.log"), options: read.("options.plist"), installed: read.("installed"),
      left: left, ipa: File.exist?(File.join(dist, "DJukeboxiOS-9.8.7.ipa")) }
  end
end

def fails(result, *words)
  check(!result[:ok] && words.all? { |word| result[:output].include?(word) } && result[:upload].empty?,
        "expected a failure mentioning #{words}: #{result[:output]}")
end

%w[true false].each do |dry_run|
  run = release(env: { "DRY_RUN" => dry_run })
  check(run[:ok] && run[:ipa] && run[:output].include?("entitlement check passed") && run[:output].include?(SIRI),
        "release failed (dry run #{dry_run}): #{run[:output]}")
  if dry_run == "true"
    check(run[:upload].empty?, "a dry run uploaded")
  else
    check(run[:upload].include?("altool --upload-app") && run[:upload].include?("ios-export/DJukebox.ipa") == false &&
          run[:upload].include?("DJukeboxiOS-9.8.7.ipa") && run[:upload].include?("--apiKey test-key"),
          "must upload the checked .ipa: #{run[:upload]}")
  end
  check(!run[:xcode].include?("-allowProvisioningUpdates") && !run[:xcode].include?("-authentication") &&
        !run[:xcode].include?("CODE_SIGNING") && !run[:xcode].include?("PROVISIONING_PROFILE_SPECIFIER") &&
        run[:xcode].include?("DJUKEBOX_APP_PROFILE=Store #{APP} & co\n") &&
        run[:xcode].include?("DJUKEBOX_ACTIVITY_PROFILE=Store #{EXT} & co\n"), "archive arguments: #{run[:xcode]}")
  ["<string>manual</string>", "<string>export</string>", SHA, "<key>#{APP}</key>", "<key>#{EXT}</key>",
   "Store #{APP} &amp; co"].each { |text| check(run[:options].include?(text), "export options lack #{text}") }
  check(run[:installed].lines.size == 4 && run[:left].empty?, "profiles not installed and removed")
  check(run[:security].include?("delete-keychain"), "keychain not deleted")
end

run = release(keep: "uuid-#{APP}")
check(run[:ok] && run[:left] == ["uuid-#{APP}"], "a profile that was already installed must stay: #{run[:output]}")

# every required entitlement, taken out of the signed app
REQUIRED.each do |key|
  run = release(signed: { APP => entitlements(APP).reject { |name, _| name == key } })
  fails(run, "lacks required entitlements", key)
end
fails(release(signed: { APP => entitlements(APP, aps: "development") }), "aps-environment")
fails(release(signed: { EXT => entitlements(APP) }), "DJukeboxLiveActivity.appex", "application-identifier")

SECRETS.each do |name|
  run = release(env: { name => "" })
  fails(run, "missing iOS signing secrets", name)
  check(run[:xcode].empty?, "a missing secret must stop before the build")
end
run = release()
check(run[:output].include?("signing identity: Apple Distribution: Stub (#{TEAM})\n"), "identity line: #{run[:output]}")

# the wrong certificate in the secret: say which one it is, in the form security prints
listing = lambda do |*names|
  rows = names.each_with_index.map { |name, i| %[  #{i + 1}) #{SHA} "#{name}" (CSSMERR_TP_NOT_TRUSTED)] }
  ["Policy: Code Signing", "  Matching identities", *rows, "     #{names.size} identities found", "",
   "  Valid identities only", *rows, "     #{names.size} valid identities found"].join("\n")
end
advice = [%(Export "Apple Distribution: <name> (#{TEAM})" with its private key from Keychain Access),
          "IOS_DIST_CERTIFICATE_P12_BASE64 and IOS_DIST_CERTIFICATE_PASSWORD again"]
[["iPhone Distribution: Stub (#{TEAM})"], ["Apple Distribution: Other (OTHERTEAM1)"],
 ["Apple Development: Stub (#{TEAM})", "Developer ID Application: Stub (#{TEAM})"], []].each do |names|
  run = release(env: { "STUB_IDENTITIES" => listing.(*names) })
  held = names.empty? ? "no signing identity was found" : "it holds #{names.map { |n| %("#{n}") }.join(', ')}."
  fails(run, "holds no 'Apple Distribution: … (#{TEAM})' certificate", held, *advice)
  check(run[:xcode].empty?, "a wrong certificate must stop before the build")
  check(!run[:output].include?(SHA) && !run[:output].include?("secret\n") &&
        !run[:output].include?(Base64.strict_encode64("p12")), "printed more than the names: #{run[:output]}")
end

stamp = ->(days) { (Time.now + days * 86_400).utc.strftime("%b %e %H:%M:%S %Y GMT") }
fails(release(env: { "CERT_END" => stamp.(-1) }), "IOS_DIST_CERTIFICATE_P12_BASE64", "expired")
run = release(env: { "CERT_END" => stamp.(10) })
check(run[:ok] && run[:output].include?("warning: the Apple Distribution certificate"), "no certificate warning")
{ APP => "IOS_APP_PROFILE_BASE64", EXT => "IOS_ACTIVITY_PROFILE_BASE64" }.each do |bundle, secret|
  fails(release(profiles: { bundle => profile(bundle, days: -1) }), secret, "expired")
  run = release(profiles: { bundle => profile(bundle, days: 10) })
  check(run[:ok] && run[:output].include?("(#{secret}) expires within 30 days"), "no profile warning")
  other = entitlements(bundle).merge("application-identifier" => "#{TEAM}.other")
  fails(release(profiles: { bundle => profile(bundle, rights: other) }), secret, "#{TEAM}.other")
  fails(release(profiles: { bundle => profile(bundle, cert: "another") }), secret, "does not include")
  fails(release(profiles: { bundle => profile(bundle, extra: { "ProvisionedDevices" => ["x"] }) }),
        secret, "not an App Store profile")
end
REQUIRED.each do |key|
  rights = entitlements(APP).reject { |name, _| name == key }
  fails(release(profiles: { APP => profile(APP, rights: rights) }), "lacks the capability #{key}")
end
fails(release(profiles: { APP => profile(APP, rights: entitlements(APP, aps: "development")) }), "not production")

run = release(info: true)
fails(run, "ITSAppUsesNonExemptEncryption must be the boolean false")
check(!run[:xcode].include?("-exportArchive"), "a wrong encryption declaration went on to export")

puts "s3639: ok"
RUBY
