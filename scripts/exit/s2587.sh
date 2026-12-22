#!/bin/bash
# Check the macOS TestFlight wiring without credentials or an upload.
set -euo pipefail
cd "$(dirname "$0")/../.."

ruby <<'RUBY'
require "base64"
require "json"
require "open3"
require "rexml/document"
require "tmpdir"
require "yaml"

def check(condition, message)
  abort "s2587: #{message}" unless condition
end

jobs = YAML.load_file(".github/workflows/release.yml").fetch("jobs")
job = jobs.fetch("macos-appstore")
check(job["name"] == "macOS App Store", "macOS App Store job is missing")
check(job["needs"].sort == %w[check version] && job["if"] == jobs.fetch("ios-app")["if"],
      "macOS App Store must run after version resolution and a successful or skipped Check")
check(jobs.fetch("upload").fetch("needs").include?("macos-appstore"),
      "draft asset upload must wait for the macOS App Store job")
{ "VERSION" => "version", "BUILD_NUMBER" => "build", "DRY_RUN" => "dry_run" }.each do |key, output|
  check(job.dig("env", key) == "${{ needs.version.outputs.#{output} }}", "missing resolved #{key}")
end
build = job.fetch("steps").find { |step| step["run"]&.include?("./release_darwin.sh --mac-appstore") }
check(build, "workflow must run release_darwin.sh --mac-appstore")
logs = job.fetch("steps").find { |step| step["uses"]&.start_with?("actions/upload-artifact@") }
check(logs && logs["if"].include?("failure()") && logs.dig("with", "path") == "dist/logs/",
      "workflow must retain failed release logs")

Dir.mktmpdir do |dir|
  stub = File.join(dir, "xcodebuild")
  File.write(stub, <<~'STUB')
    #!/usr/bin/env ruby
    require "fileutils"
    require "json"
    require "rexml/document"
    File.open(ENV.fetch("XCODE_CALLS"), "a") { |file| file.puts(JSON.generate(ARGV)) }
    if ARGV.first == "archive"
      contents = ARGV.include?("generic/platform=macOS") ? "Contents" : ""
      app = File.join(ARGV.fetch(ARGV.index("-archivePath") + 1), "Products/Applications/Stub.app", contents)
      FileUtils.mkdir_p(app)
      File.write(File.join(app, "Info.plist"),
                 '<plist version="1.0"><dict><key>ITSAppUsesNonExemptEncryption</key><false/></dict></plist>')
    end
    if ARGV.first == "-exportArchive"
      options = File.read(ARGV.fetch(ARGV.index("-exportOptionsPlist") + 1))
      dict = REXML::Document.new(options).elements["plist/dict"]
      pairs = dict.elements.to_a.each_slice(2).map { |key, value| [key.text, value.text || value.name] }
      File.write(ENV.fetch("XCODE_OPTIONS"), JSON.generate(pairs.to_h))
      if ENV["FAIL_EXPORT"] == "true"
        warn "error: No signing certificate Mac Installer Distribution found"
        exit 1
      end
    end
  STUB
  File.chmod(0755, stub)
  calls_file = File.join(dir, "calls.jsonl")
  options_file = File.join(dir, "options.json")
  env = {
    "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "XCODE_CALLS" => calls_file, "XCODE_OPTIONS" => options_file,
    "APPLE_API_KEY_ID" => "test-key", "APPLE_API_ISSUER_ID" => "test-issuer",
    "APPLE_API_KEY_PATH" => nil, "APPLE_API_KEY_P8_BASE64" => Base64.strict_encode64("stub-key"),
    "APPLE_TEAM_ID" => "G3L75S65V9", "VERSION" => "9.8.7", "BUILD_NUMBER" => "42"
  }
  dist = File.join(dir, "dist")
  run = lambda do |overrides, target = "--mac-appstore"|
    File.write(calls_file, "")
    output, status = Open3.capture2e(env.merge(overrides), "./release_darwin.sh", target, "--dist", dist)
    [output, status, File.readlines(calls_file).map { |line| JSON.parse(line) }]
  end

  { "true" => "export", "false" => "upload" }.each do |dry_run, destination|
    output, status, calls = run.call("DRY_RUN" => dry_run)
    check(status.success? && calls.map(&:first) == %w[archive -exportArchive], "expected archive and export: #{output}")
    archive, export = calls
    check(archive.include?("generic/platform=macOS") && archive[archive.index("-scheme") + 1] == "DJukebox" &&
          (%w[MARKETING_VERSION=9.8.7 CURRENT_PROJECT_VERSION=42 CODE_SIGN_STYLE=Automatic] - archive).empty?,
          "archive must target the Mac scheme with the supplied version, build and automatic signing")
    check(calls.all? { |call| (%w[-allowProvisioningUpdates -authenticationKeyPath -authenticationKeyID -authenticationKeyIssuerID] - call).empty? },
          "archive and export must use API key provisioning")
    check(export.include?(File.join(dist, "DJukeboxMac-AppStore-9.8.7.xcarchive")), "unexpected archive path")
    check(destination != "export" || export.include?(File.join(dist, "DJukeboxMac-AppStore-9.8.7")),
          "dry run must keep the package in the output directory")
    options = JSON.parse(File.read(options_file))
    check(options == { "method" => "app-store-connect", "destination" => destination, "teamID" => env["APPLE_TEAM_ID"],
                       "signingStyle" => "automatic", "manageAppVersionAndBuildNumber" => "false" },
          "unexpected App Store export options")
  end

  output, status, = run.call("DRY_RUN" => "true", "FAIL_EXPORT" => "true")
  check(!status.success? && output.include?("Admin or App Manager") && output.include?("APPLE_API_KEY_P8_BASE64") &&
        File.read(File.join(dist, "logs", "mac-appstore-export.log")).include?("Mac Installer Distribution"),
        "certificate failure must explain the key permissions and retain the Xcode error")

  output, status, calls = run.call({ "DRY_RUN" => "true" }, "--ios")
  check(status.success? && calls.map(&:first) == ["archive"] && calls.first.include?("generic/platform=iOS"),
        "iOS dry run must still stop after archiving: #{output}")
end

puts "s2587: ok"
RUBY
