#!/bin/bash
# Exercise the macOS App Store workflow without Apple credentials or Xcode.
set -euo pipefail
cd "$(dirname "$0")/../.."

ruby <<'RUBY'
require "open3"
require "tmpdir"
require "yaml"

def check(condition, message)
  abort "s2782: #{message}" unless condition
end

jobs = YAML.load_file(".github/workflows/release.yml").fetch("jobs")
job = jobs.fetch("macos-appstore")
steps = job.fetch("steps")
archive = steps.find { |step| step["name"] == "Archive for TestFlight" }
secrets = {
  "APPLE_TEAM_ID" => "APPLE_TEAM_ID",
  "APPLE_API_KEY_P8_BASE64" => "MAC_APPSTORE_API_KEY_P8_BASE64",
  "APPLE_API_KEY_ID" => "MAC_APPSTORE_API_KEY_ID",
  "APPLE_API_ISSUER_ID" => "MAC_APPSTORE_API_ISSUER_ID"
}
check(archive.fetch("env") == secrets.transform_values { |name| "${{ secrets.#{name} }}" },
      "macOS App Store must use the dedicated key and shared team ID")
check(job.dig("env", "DRY_RUN") == "${{ needs.version.outputs.dry_run }}", "missing resolved dry-run mode")

other_jobs = jobs.reject { |id, _job| %w[macos-appstore ios-app].include?(id) }
check(!other_jobs.to_s.include?("secrets.MAC_APPSTORE_"), "dedicated key must be scoped to macOS App Store and iOS")
ios_env = jobs.fetch("ios-app").fetch("steps").find { |step| step["name"] == "Archive for TestFlight" }.fetch("env")
check(secrets.all? { |name, secret| ios_env[name] == "${{ secrets.#{secret} }}" },
      "ios-app must use the dedicated key and shared team ID")
{ "macos-app" => "Archive, sign, notarize and package",
  "server" => "Build, sign, notarize and package" }.each do |id, step_name|
  env = jobs.fetch(id).fetch("steps").find { |step| step["name"] == step_name }.fetch("env")
  check(secrets.keys.all? { |name| env[name] == "${{ secrets.#{name} }}" },
        "#{id} must still use the shared key and team ID")
end

logs = steps.find { |step| step.dig("with", "name") == "macos-appstore-logs" }
check(logs && logs["if"] == "failure()" && logs["uses"].start_with?("actions/upload-artifact@") &&
      logs.dig("with", "path") == "dist/logs/", "failed dry and real runs must upload the build logs")

Dir.mktmpdir do |dir|
  File.write(File.join(dir, "release_darwin.sh"), <<~'SH')
    #!/bin/bash
    printf '%s\n' "$@" "$DRY_RUN" "$APPLE_TEAM_ID" "$APPLE_API_KEY_P8_BASE64" \
      "$APPLE_API_KEY_ID" "$APPLE_API_ISSUER_ID" > calls
    exit "$RELEASE_STATUS"
  SH
  File.chmod(0755, File.join(dir, "release_darwin.sh"))
  calls = File.join(dir, "calls")
  credentials = secrets.transform_values { |name| "dummy-#{name.downcase}" }
  run_archive = lambda do |overrides|
    File.delete(calls) if File.exist?(calls)
    env = credentials.merge("DRY_RUN" => "true", "RELEASE_STATUS" => "0").merge(overrides)
    Open3.capture2e(env, "bash", "-e", "-c", archive.fetch("run"), chdir: dir)
  end

  secrets.each do |variable, secret|
    output, status = run_archive.call(variable => "")
    check(status.exitstatus == 1 && !File.exist?(calls) &&
          output.strip == "::error::Missing macOS App Store secrets: #{secret}",
          "missing #{secret} must fail before release and report only the secret name")
  end

  %w[true false].each do |dry_run|
    %w[0 42].each do |release_status|
      _output, status = run_archive.call("DRY_RUN" => dry_run, "RELEASE_STATUS" => release_status)
      check(status.exitstatus == release_status.to_i && File.exist?(calls) &&
            File.readlines(calls, chomp: true) == ["--mac-appstore", dry_run, *credentials.values],
            "workflow must pass credentials and dry-run mode to the release script and propagate its exit status")
    end
  end
end

puts "s2782: ok"
RUBY
