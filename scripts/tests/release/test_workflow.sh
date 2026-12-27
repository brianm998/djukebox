#!/bin/bash
# The release workflow's local contract: version resolution, job order, secrets
# and the draft upload. Nothing is signed or uploaded.
set -euo pipefail
cd "$(dirname "$0")/../../.."

ruby <<'RUBY'
require "./scripts/tests/release/lib"
require "json"
require "yaml"

workflow = YAML.load_file(".github/workflows/release.yml")
events = workflow["on"] || workflow.fetch(true)
inputs = events.fetch("workflow_dispatch").fetch("inputs")
check(events.dig("push", "tags") == ["release/*"], "a release/* tag must start a release")
check((%w[build dry_run version] - inputs.keys).empty? && inputs.dig("dry_run", "default") == false,
      "dispatch must accept version, build and dry_run, and upload by default")

jobs = workflow.fetch("jobs")
resolve = jobs.fetch("version").fetch("steps").find { |step| step["id"] == "ver" }
version, status = Open3.capture2("scripts/version.sh")
check(status.success?, "could not read the source version")
version = version.strip
next_version = version == "9.9.9" ? "9.9.10" : "9.9.9"

Dir.mktmpdir do |dir|
  secrets = resolve.fetch("env").select { |_key, value| value.include?("secrets.") }.keys
  env = secrets.map { |name| [name, "test-secret"] }.to_h.merge(
    "GITHUB_OUTPUT" => File.join(dir, "outputs"),
    "GITHUB_EVENT_NAME" => "workflow_dispatch", "GITHUB_REF_NAME" => "develop",
    "GITHUB_RUN_NUMBER" => "10", "GITHUB_RUN_ATTEMPT" => "2",
    "INPUT_VERSION" => next_version, "INPUT_BUILD" => "3", "INPUT_DRY_RUN" => "true"
  )
  run_resolve = lambda do |overrides|
    File.write(env.fetch("GITHUB_OUTPUT"), "")
    output, status = Open3.capture2e(env.merge(overrides), "bash", "-eo", "pipefail", "-c", resolve.fetch("run"))
    [output, status, File.readlines(env.fetch("GITHUB_OUTPUT"), chomp: true)]
  end

  output, status, values = run_resolve.call({})
  check(status.success?, "dry run rejected a different version: #{output}")
  check(values.sort == ["version=#{next_version}", "build=3", "tag=release/#{next_version}-3",
                        "dry_run=true", "mason_run=true"].sort, "dry run resolved unexpected outputs")

  output, status, = run_resolve.call("INPUT_DRY_RUN" => "false")
  check(!status.success? && output.include?("does not match"), "real dispatch accepted a different version")

  output, status, values = run_resolve.call(
    "GITHUB_EVENT_NAME" => "push", "GITHUB_REF_NAME" => "release/#{version}-4"
  )
  check(status.success? && (["version=#{version}", "build=4", "tag=release/#{version}-4",
                             "dry_run=false", "mason_run=true"] - values).empty?,
        "tag did not supply the version and build: #{output}")

  missing = secrets.map { |name| [name, ""] }.to_h
  output, status, = run_resolve.call(missing)
  check(!status.success? && secrets.all? { |name| output.include?(name) } && !output.include?("test-secret"),
        "missing credentials did not fail with their names")
  output, status, values = run_resolve.call(missing.merge("INPUT_BUILD" => "", "INPUT_VERSION" => "", "INPUT_DRY_RUN" => ""))
  check(status.success? && (["version=#{version}", "build=10.2", "mason_run=false"] - values).empty?,
        "plain manual dispatch lost its fallbacks: #{output}")

  upload = jobs.fetch("upload").fetch("steps").find { |step| step["run"] }
  stub = File.join(dir, "gh")
  File.write(stub, <<~SH)
    #!/bin/sh
    printf '%s\n' "$*" >> "$GH_LOG"
    case "$2" in
      view) echo "$IS_DRAFT"; exit "$VIEW_EXIT" ;;
      upload) exit 0 ;;
    esac
    exit 1
  SH
  File.chmod(0755, stub)
  log = File.join(dir, "gh.log")
  upload_env = {
    "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "GH_LOG" => log,
    "TAG" => "release/#{version}-4", "GITHUB_REPOSITORY" => "test/djukebox", "VERSION" => version
  }
  run_upload = lambda do |is_draft, view_exit|
    File.write(log, "")
    output, status = Open3.capture2e(upload_env.merge("IS_DRAFT" => is_draft, "VIEW_EXIT" => view_exit),
                                     "bash", "-eo", "pipefail", "-c", upload.fetch("run"), chdir: dir)
    [output, status, File.readlines(log, chomp: true)]
  end

  assets = ["release-artifacts/server/djukebox-server-macos-#{version}.tar.gz",
            "release-artifacts/server/DJukebox-Server-#{version}.dmg",
            "release-artifacts/macos-app/DJukebox-#{version}.dmg"]
  output, status, calls = run_upload.call("true", "0")
  check(!status.success? && calls.empty? && assets.all? { |asset| output.include?(asset) },
        "missing release assets did not stop the upload")
  assets.each do |asset|
    path = File.join(dir, asset)
    FileUtils.mkdir_p(File.dirname(path))
    FileUtils.touch(path)
  end

  # the server dmg is as required as the rest
  server_dmg = File.join(dir, assets.fetch(1))
  File.delete(server_dmg)
  output, status, calls = run_upload.call("true", "0")
  check(!status.success? && calls.empty? && output.include?(assets.fetch(1)),
        "a missing server dmg did not stop the upload")
  FileUtils.touch(server_dmg)

  patterns = File.read(".mason/release.toml")[/^\[train\.assets\]\npatterns = (\[.*\])$/, 1]
  check(patterns && JSON.parse(patterns).map { |name| name.sub("{version}", version) }.sort ==
        assets.map { |asset| File.basename(asset) }.sort,
        ".mason/release.toml must list the assets the workflow uploads")

  view = "release view release/#{version}-4 --repo test/djukebox --json isDraft --jq .isDraft"
  [["false", "0"], ["", "1"]].each do |draft_result, view_exit|
    _output, status, calls = run_upload.call(draft_result, view_exit)
    check(!status.success? && calls == [view], "upload proceeded without a confirmed draft")
  end
  _output, status, calls = run_upload.call("true", "0")
  expected_upload = "release upload release/#{version}-4 --repo test/djukebox --clobber #{assets.join(' ')}"
  check(status.success? && calls == [view, expected_upload], "verified draft did not receive the expected assets")
end

# The release train must declare each secret the workflow reads.
declared = File.read(".mason/release.toml", encoding: "UTF-8").scan(/\{ name = "(\w+)", scope = "repo" \}/).flatten
used = File.read(".github/workflows/release.yml", encoding: "UTF-8").scan(/\bsecrets\.([A-Z0-9_]+)/).flatten.uniq
undeclared = used - declared - ["GITHUB_TOKEN"]
check(undeclared.empty?, ".mason/release.toml does not declare: #{undeclared.join(', ')}")

# ── Every build job ─────────────────────────────────────────────────────────
targets = { "server" => "--server", "macos-app" => "--mac", "ios-app" => "--ios",
            "macos-appstore" => "--mac-appstore" }
targets.each do |id, target|
  job = jobs.fetch(id)
  check(job["needs"].sort == %w[check version] && job["if"] == jobs.fetch("ios-app")["if"],
        "#{id} must run after version resolution and a successful or skipped Check")
  check(jobs.fetch("upload").fetch("needs").include?(id), "draft asset upload must wait for #{id}")
  check(job.fetch("steps").any? { |step| step["run"].to_s.match?(%r{\./release_darwin\.sh #{target}$}) },
        "#{id} must run release_darwin.sh #{target}")
  { "VERSION" => "version", "BUILD_NUMBER" => "build" }.each do |key, output|
    check(job.dig("env", key) == "${{ needs.version.outputs.#{output} }}", "#{id}: missing resolved #{key}")
  end
end
check(!jobs.fetch("ios-app").to_s.include?("secrets.APPLE_CERTIFICATE"),
      "the iOS job must not read the Developer ID certificate")

steps = jobs.fetch("ios-app").fetch("steps")
gate = steps.find { |step| step["id"] == "secrets" }
release = steps.find { |step| step["name"] == "Archive for TestFlight" }
ios_secrets = %w[IOS_DIST_CERTIFICATE_P12_BASE64 IOS_DIST_CERTIFICATE_PASSWORD
                 IOS_APP_PROFILE_BASE64 IOS_ACTIVITY_PROFILE_BASE64]
ios_secrets.each do |name|
  check(release.dig("env", name) == "${{ secrets.#{name} }}", "workflow does not pass #{name}")
end
Dir.mktmpdir do |dir|
  env = gate.fetch("env").keys.to_h { |key| [key, "x"] }.merge("GITHUB_OUTPUT" => File.join(dir, "out"))
  ios_secrets.each do |name|
    output, status = Open3.capture2e(env.merge(name => ""), "bash", "-eo", "pipefail", "-c", gate.fetch("run"))
    check(!status.success? && output.include?(name), "the job must fail naming #{name}: #{output}")
  end
end

server_steps = jobs.fetch("server").fetch("steps")
artifact = server_steps.find { |step| step.dig("with", "name") == "server" }
check(artifact.dig("with", "path").split("\n") ==
      ["dist/djukebox-server-macos-${{ needs.version.outputs.version }}.tar.gz",
       "dist/DJukebox-Server-${{ needs.version.outputs.version }}.dmg"],
      "the server job must hand both server files to the upload job")
cache = server_steps.find { |step| step["uses"].to_s.start_with?("actions/cache@") }
check(cache.dig("with", "path").split.include?("server_setup/.build"), "server_setup/.build must be cached")
check(jobs.fetch("check").fetch("steps").any? { |step| step["run"] == "scripts/ci/test-package.sh server_setup" },
      "the manual check must test server_setup")

# ── macOS App Store ─────────────────────────────────────────────────────────
job = jobs.fetch("macos-appstore")
steps = job.fetch("steps")
archive = steps.find { |step| step["name"] == "Archive for TestFlight" }
secrets = {
  "APPLE_TEAM_ID" => "APPLE_TEAM_ID",
  "APPLE_API_KEY_P8_BASE64" => "MAC_APPSTORE_API_KEY_P8_BASE64",
  "APPLE_API_KEY_ID" => "MAC_APPSTORE_API_KEY_ID",
  "APPLE_API_ISSUER_ID" => "MAC_APPSTORE_API_ISSUER_ID"
}
signing = %w[IOS_DIST_CERTIFICATE_P12_BASE64 IOS_DIST_CERTIFICATE_PASSWORD MAC_APP_PROFILE_BASE64
             MAC_INSTALLER_DIST_CERTIFICATE_P12_BASE64 MAC_INSTALLER_DIST_CERTIFICATE_PASSWORD]
required = secrets.merge(signing.to_h { |name| [name, name] })
passed = required.merge("KEYCHAIN_PASSWORD" => "KEYCHAIN_PASSWORD")
check(archive.fetch("env") == passed.transform_values { |name| "${{ secrets.#{name} }}" },
      "macOS App Store must use the dedicated key, shared team ID and its signing secrets")
check(!job.to_s.include?("secrets.APPLE_CERTIFICATE"),
      "the macOS App Store job must not read the Developer ID certificate")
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
  credentials = required.transform_values { |name| "dummy-#{name.downcase}" }
  run_archive = lambda do |overrides|
    File.delete(calls) if File.exist?(calls)
    env = credentials.merge("DRY_RUN" => "true", "RELEASE_STATUS" => "0").merge(overrides)
    Open3.capture2e(env, "bash", "-e", "-c", archive.fetch("run"), chdir: dir)
  end

  required.each do |variable, secret|
    output, status = run_archive.call(variable => "")
    check(status.exitstatus == 1 && !File.exist?(calls) &&
          output.strip == "::error::Missing macOS App Store secrets: #{secret}",
          "missing #{secret} must fail before release and report only the secret name")
  end

  %w[true false].each do |dry_run|
    %w[0 42].each do |release_status|
      _output, status = run_archive.call("DRY_RUN" => dry_run, "RELEASE_STATUS" => release_status)
      check(status.exitstatus == release_status.to_i && File.exist?(calls) &&
            File.readlines(calls, chomp: true) == ["--mac-appstore", dry_run, *credentials.values_at(*secrets.keys)],
            "workflow must pass credentials and dry-run mode to the release script and propagate its exit status")
    end
  end
end
RUBY
