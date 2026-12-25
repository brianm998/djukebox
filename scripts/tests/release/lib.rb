# Shared by the Ruby release tests.
require "base64"
require "fileutils"
require "json"
require "open3"
require "tmpdir"

XCODEBUILD_STUB = File.expand_path("stubs/xcodebuild", __dir__)

def check(condition, message)
  abort "#{message}" unless condition
end

# The stub's calls, each an array of arguments.
def xcode_calls(file)
  File.exist?(file) ? File.readlines(file, chomp: true).map { |line| line.split("\t") } : []
end

def install_stub(bin, name, body)
  File.write(File.join(bin, name), body)
  File.chmod(0755, File.join(bin, name))
end
