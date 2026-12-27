#!/bin/bash
# The macOS App Store release: archive, export and upload arguments, and the
# refusal of an archive that does not declare
# ITSAppUsesNonExemptEncryption = false. No credentials, Xcode build or upload.
set -euo pipefail
cd "$(dirname "$0")/../../.."

fail() { echo "appstore: $*" >&2; exit 1; }
for plist in ios_client/DJukeboxiOS/DJukeboxiOS/Info.plist mac_client/DJukeboxMac/DJukeboxMac/Info.plist; do
    value="$(plutil -extract ITSAppUsesNonExemptEncryption xml1 -o - "$plist")" || fail "$plist: no key"
    case "$value" in *"<false/>"*) ;; *) fail "$plist: not the boolean false";; esac
done

ruby <<'RUBY'
require "./scripts/tests/release/lib"

Dir.mktmpdir do |dir|
  FileUtils.cp(XCODEBUILD_STUB, dir)
  info_file = File.join(dir, "Info.plist")
  calls_file = File.join(dir, "calls")
  options_file = File.join(dir, "options.plist")
  env = {
    "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "XCODE_CALLS" => calls_file, "XCODE_OPTIONS" => options_file,
    "STUB_INFO_PLIST" => info_file,
    "APPLE_API_KEY_ID" => "test-key", "APPLE_API_ISSUER_ID" => "test-issuer",
    "APPLE_API_KEY_PATH" => nil, "APPLE_API_KEY_P8_BASE64" => Base64.strict_encode64("stub-key"),
    "APPLE_TEAM_ID" => "G3L75S65V9", "VERSION" => "9.8.7", "BUILD_NUMBER" => "42"
  }
  dist = File.join(dir, "dist")
  run = lambda do |overrides, target = "--mac-appstore"|
    File.write(calls_file, "")
    output, status = Open3.capture2e(env.merge(overrides), "./release_darwin.sh", target, "--dist", dist)
    [output, status, xcode_calls(calls_file)]
  end

  # ── The encryption declaration ──
  key = "<key>ITSAppUsesNonExemptEncryption</key>"
  %w[true false].each do |dry_run|
    ["", "#{key}<true/>", "#{key}<string>false</string>"].each do |entry|
      File.write(info_file, %(<plist version="1.0"><dict>#{entry}</dict></plist>))
      output, status, calls = run.call("DRY_RUN" => dry_run)
      check(!status.success? && output.include?("ITSAppUsesNonExemptEncryption must be the boolean false"),
            "DRY_RUN=#{dry_run} accepted '#{entry}' or failed for another reason: #{output}")
      check(calls.map(&:first) == %w[archive], "'#{entry}' went on to export")
    end
  end
  File.write(info_file, %(<plist version="1.0"><dict>#{key}<false/></dict></plist>))

  { "true" => "export", "false" => "upload" }.each do |dry_run, destination|
    output, status, calls = run.call("DRY_RUN" => dry_run)
    check(status.success? && calls.map(&:first) == %w[archive -exportArchive], "expected archive and export: #{output}")
    archive, export = calls
    check(archive.include?("generic/platform=macOS") && archive[archive.index("-scheme") + 1] == "DJukebox" &&
          (%w[MARKETING_VERSION=9.8.7 CURRENT_PROJECT_VERSION=42 CODE_SIGN_STYLE=Automatic] - archive).empty?,
          "archive must target the Mac scheme with the supplied version, build and automatic signing")
    check(%w[DJUKEBOX_COMMIT= DJUKEBOX_COMMIT_DATE=].all? { |key| archive.any? { |a| a.start_with?(key) } },
          "archive must stamp the commit and its date")
    check(calls.all? { |call| (%w[-allowProvisioningUpdates -authenticationKeyPath -authenticationKeyID -authenticationKeyIssuerID] - call).empty? },
          "archive and export must use API key provisioning")
    check(export.include?(File.join(dist, "DJukeboxMac-AppStore-9.8.7.xcarchive")), "unexpected archive path")
    check(destination != "export" || export.include?(File.join(dist, "DJukeboxMac-AppStore-9.8.7")),
          "dry run must keep the package in the output directory")
    json, = Open3.capture2("plutil", "-convert", "json", "-o", "-", options_file)
    options = JSON.parse(json)
    check(options == { "method" => "app-store-connect", "destination" => destination, "teamID" => env["APPLE_TEAM_ID"],
                       "signingStyle" => "automatic", "manageAppVersionAndBuildNumber" => false },
          "unexpected App Store export options")
  end

  output, status, = run.call("DRY_RUN" => "true", "FAIL_EXPORT" => "true")
  check(!status.success? && output.include?("Admin or App Manager") && output.include?("APPLE_API_KEY_P8_BASE64") &&
        File.read(File.join(dist, "logs", "mac-appstore-export.log")).include?("Mac Installer Distribution"),
        "certificate failure must explain the key permissions and retain the Xcode error")
end
RUBY
