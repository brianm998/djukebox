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

# A property list, for stub profiles and signatures.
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
