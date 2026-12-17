# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"

# A small JSON key-value store for uploaded pages and agents. Each namespace is
# one JSON object in <dir>/<namespace>.json, written to a temp file and renamed
# so a crash never leaves half a file. Namespaces are created on first write.
# Everything lives in this one process, so namespaces are cached in memory
# after their first read and one mutex serializes writes.
class KvStore
  NAME = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/
  KEY = /\A[A-Za-z0-9._:-]{1,200}\z/
  MAX_VALUE_BYTES = 256 * 1024
  MAX_NAMESPACE_BYTES = 5 * 1024 * 1024

  class Invalid < StandardError; end

  def initialize(dir)
    @dir = dir
    @mutex = Mutex.new
    @cache = {}
  end

  def self.valid_name?(name) = NAME.match?(name.to_s)
  def self.valid_key?(key) = KEY.match?(key.to_s)

  # [{ "name" =>, "keys" => }] for every namespace on disk, by name.
  def namespaces
    return [] unless File.directory?(@dir)

    Dir.children(@dir).filter_map do |file|
      name = file.delete_suffix(".json")
      next unless file.end_with?(".json") && self.class.valid_name?(name)

      { "name" => name, "keys" => entries(name).size }
    end.sort_by { |ns| ns["name"] }
  end

  def entries(namespace)
    check_name!(namespace)
    @mutex.synchronize { load(namespace).dup }
  end

  def fetch(namespace, key)
    check_name!(namespace)
    check_key!(key)
    @mutex.synchronize { load(namespace).fetch(key) { return nil } }
  end

  def key?(namespace, key)
    check_name!(namespace)
    check_key!(key)
    @mutex.synchronize { load(namespace).key?(key) }
  end

  # :created, :updated, or :exists (only_new and the key was already there).
  def put(namespace, key, value, only_new: false)
    result = merge(namespace, { key => value }, only_new: only_new)
    result[:created].any? ? :created : result[:updated].any? ? :updated : :exists
  end

  # Writes every pair at once. With only_new, keys already stored are left as
  # they are, which makes the namespace append-only for that caller.
  # Returns { created: [keys], updated: [keys], entries: everything stored }.
  def merge(namespace, pairs, only_new: false)
    check_name!(namespace)
    raise Invalid, "entries must be a JSON object" unless pairs.is_a?(Hash)

    pairs.each do |key, value|
      check_key!(key)
      raise Invalid, "value of #{key} is over #{MAX_VALUE_BYTES / 1024} KB" if JSON.generate(value).bytesize > MAX_VALUE_BYTES
    end

    @mutex.synchronize do
      current = load(namespace)
      created = pairs.keys.reject { |key| current.key?(key) }
      updated = only_new ? [] : pairs.keys.select { |key| current.key?(key) && current[key] != pairs[key] }
      changes = pairs.slice(*(created + updated))
      unless changes.empty?
        merged = current.merge(changes)
        write(namespace, merged)
        current = merged
      end
      { created: created, updated: updated, entries: current.dup }
    end
  end

  # True when the key existed.
  def delete(namespace, key)
    check_name!(namespace)
    check_key!(key)
    @mutex.synchronize do
      current = load(namespace)
      next false unless current.key?(key)

      remaining = current.except(key)
      write(namespace, remaining)
      true
    end
  end

  private

  def check_name!(namespace)
    raise Invalid, "namespace must match #{NAME.source}" unless self.class.valid_name?(namespace)
  end

  def check_key!(key)
    raise Invalid, "key must match #{KEY.source}" unless self.class.valid_key?(key)
  end

  def path(namespace) = File.join(@dir, "#{namespace}.json")

  def load(namespace)
    @cache[namespace] ||= begin
      data = JSON.parse(File.read(path(namespace)))
      data.is_a?(Hash) ? data : {}
    rescue Errno::ENOENT
      {}
    end
  end

  def write(namespace, data)
    json = JSON.generate(data)
    raise Invalid, "namespace #{namespace} would be over #{MAX_NAMESPACE_BYTES / 1024 / 1024} MB" if json.bytesize > MAX_NAMESPACE_BYTES

    FileUtils.mkdir_p(@dir)
    temp = "#{path(namespace)}.#{SecureRandom.hex(4)}.tmp"
    File.write(temp, json)
    File.rename(temp, path(namespace))
    @cache[namespace] = data
  ensure
    FileUtils.rm_f(temp) if temp && File.exist?(temp)
  end
end
