# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"

# The names pinned to the top of /index, most recently pinned first. Stored as
# a JSON array of names and re-read on every call, so there is no cache to go
# stale. A pin whose file is gone is ignored by the listing, not deleted.
class Pins
  def initialize(path)
    @path = path
    @mutex = Mutex.new
  end

  def list
    names = JSON.parse(File.read(@path))
    names.is_a?(Array) ? names.grep(String) : []
  rescue Errno::ENOENT, JSON::ParserError
    []
  end

  def pinned?(name)
    list.include?(name)
  end

  def pin(name)
    @mutex.synchronize { write([name] + (list - [name])) }
  end

  def unpin(name)
    @mutex.synchronize { write(list - [name]) }
  end

  private

  # Written to a temp file and renamed, so a crash never leaves half a file.
  def write(names)
    FileUtils.mkdir_p(File.dirname(@path))
    temp = "#{@path}.#{SecureRandom.hex(4)}.tmp"
    File.write(temp, JSON.generate(names))
    File.rename(temp, @path)
  ensure
    FileUtils.rm_f(temp) if temp
  end
end
