# frozen_string_literal: true

require "json"
require_relative "kv_store"

# HTTP face of KvStore, mounted at /kv. The caller has already checked auth.
#
#   GET    /kv                  {"namespaces": [{"name", "keys"}]}
#   GET    /kv/<ns>             every entry, {} for a namespace never written
#   POST   /kv/<ns>             JSON object of entries; ?only_new=1 keeps keys
#                               already stored (append-only). Answers
#                               {"created", "updated", "entries"}
#   GET    /kv/<ns>/<key>       the value, 404 when missing
#   PUT    /kv/<ns>/<key>       JSON body; If-None-Match: * answers 412 when
#                               the key exists instead of overwriting it
#   DELETE /kv/<ns>/<key>       204, or 404 when missing
class KvApi
  HEADERS = { "content-type" => "application/json", "cache-control" => "no-store" }.freeze
  MAX_BODY = KvStore::MAX_NAMESPACE_BYTES

  def initialize(store)
    @store = store
  end

  def call(req)
    parts = req.path_info.delete_prefix("/kv").split("/", -1).drop(1)
    case [req.request_method, *parts]
    in ["GET"] then json(200, namespaces: @store.namespaces)
    in ["GET", ns] then json(200, @store.entries(ns))
    in ["POST", ns] then merge(req, ns)
    in ["GET", ns, key]
      @store.key?(ns, key) ? json(200, @store.fetch(ns, key)) : json(404, error: "not found")
    in ["PUT", ns, key] then put(req, ns, key)
    in ["DELETE", ns, key]
      @store.delete(ns, key) ? [204, HEADERS.dup, []] : json(404, error: "not found")
    in [_, *] if parts.size <= 2 then json(405, error: "method not allowed")
    else json(404, error: "not found")
    end
  rescue KvStore::Invalid => e
    json(422, error: e.message)
  rescue JSON::ParserError
    json(400, error: "body must be JSON")
  rescue BodyTooLarge
    json(413, error: "body over #{MAX_BODY / 1024 / 1024} MB")
  end

  private

  class BodyTooLarge < StandardError; end

  def merge(req, ns)
    only_new = %w[1 true].include?(req.GET["only_new"]) # req.params would eat a form-encoded body
    result = @store.merge(ns, body(req), only_new: only_new)
    json(200, result)
  end

  def put(req, ns, key)
    only_new = req.get_header("HTTP_IF_NONE_MATCH").to_s.strip == "*"
    value = body(req)
    case @store.put(ns, key, value, only_new: only_new)
    when :created then json(201, value)
    when :updated then json(200, value)
    else json(412, error: "#{key} already exists")
    end
  end

  def body(req)
    raw = req.body&.read(MAX_BODY + 1).to_s
    raise BodyTooLarge if raw.bytesize > MAX_BODY

    JSON.parse(raw)
  end

  def json(status, data)
    [status, HEADERS.dup, [JSON.generate(data)]]
  end
end
