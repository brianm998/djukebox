#!/bin/bash
# Exercise the release workflow's local contract without signing or uploading.
set -euo pipefail
cd "$(dirname "$0")/../.."

ruby <<'RUBY'
require "yaml"
require "open3"
require "tmpdir"
require "fileutils"

def check(condition, message)
  abort "s2585: #{message}" unless condition
end

workflow = YAML.load_file(".github/workflows/release.yml")
events = workflow["on"] || workflow.fetch(true)
inputs = events.fetch("workflow_dispatch").fetch("inputs")
check(events.dig("push", "tags") == ["release/*"], "release tag trigger changed")
check(inputs.keys.sort == %w[build dry_run version] &&
      inputs.dig("version", "type") == "string" && inputs.dig("build", "type") == "string" &&
      inputs.dig("dry_run", "type") == "boolean" && inputs.dig("dry_run", "default") == false,
      "dispatch must accept version, build and dry_run")

jobs = workflow.fetch("jobs")
["Resolve version", "Server", "macOS App", "iOS App", "Upload to draft release"].each do |name|
  check(jobs.values.count { |job| job["name"] == name } == 1, "expected one '#{name}' job")
end

resolve = jobs.fetch("version").fetch("steps").find { |step| step["id"] == "ver" }
version, status = Open3.capture2("scripts/version.sh")
check(status.success?, "could not read the source version")
version = version.strip
next_version = version == "9.9.9" ? "9.9.10" : "9.9.9"

Dir.mktmpdir do |dir|
  secrets = resolve.fetch("env").select { |_key, value| value.include?("secrets.") }.keys
  check(secrets.size == 7, "expected seven release secrets")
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
            "release-artifacts/macos-app/DJukebox-#{version}.dmg"]
  output, status, calls = run_upload.call("true", "0")
  check(!status.success? && calls.empty? && assets.all? { |asset| output.include?(asset) },
        "missing release assets did not stop the upload")
  assets.each do |asset|
    path = File.join(dir, asset)
    FileUtils.mkdir_p(File.dirname(path))
    FileUtils.touch(path)
  end

  view = "release view release/#{version}-4 --repo test/djukebox --json isDraft --jq .isDraft"
  [["false", "0"], ["", "1"]].each do |draft_result, view_exit|
    _output, status, calls = run_upload.call(draft_result, view_exit)
    check(!status.success? && calls == [view], "upload proceeded without a confirmed draft")
  end
  _output, status, calls = run_upload.call("true", "0")
  expected_upload = "release upload release/#{version}-4 --repo test/djukebox --clobber #{assets.join(' ')}"
  check(status.success? && calls == [view, expected_upload], "verified draft did not receive both expected assets")
end

puts "s2585: ok"
RUBY
