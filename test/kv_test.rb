# frozen_string_literal: true

ENV["AUTH_TOKEN"] = "test-token"

require "minitest/autorun"
require "fileutils"
require "json"
require "rack"
require "rack/mock_request"
require "tmpdir"
require_relative "../app"

class KvTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("file_server-kv-")
    ENV["FILES_DIR"] = File.join(@dir, "files")
    FileUtils.mkdir_p(ENV["FILES_DIR"])
    @session = Session.new(secret: "s" * 64)
    @store = KvStore.new(File.join(@dir, "kv"))
    @app = FileServerApp.new(session: @session, kv: @store, pins: Pins.new(File.join(@dir, "pins.json")))
  end

  def teardown
    ENV.delete("FILES_DIR")
    FileUtils.remove_entry(@dir)
  end

  def call(method, path, body: nil, auth: :token, headers: {})
    env = Rack::MockRequest.env_for("https://files.chiq.me#{path}", method: method, input: body && JSON.generate(body),
                                                                    "HTTP_HOST" => "files.chiq.me")
    case auth
    when :token then env["HTTP_AUTHORIZATION"] = "Bearer test-token"
    when :cookie then env["HTTP_COOKIE"] = "#{Session::COOKIE}=#{@session.issue}"
    end
    headers.each { |k, v| env[k] = v }
    status, h, chunks = @app.call(env)
    text = +""
    chunks.each { |c| text << c }
    [status, h, h["content-type"] == "application/json" && !text.empty? ? JSON.parse(text) : text]
  end

  # --- store ----------------------------------------------------------------

  def test_store_persists_across_instances
    @store.put("page", "a", { "x" => 1 })
    assert_equal({ "a" => { "x" => 1 } }, KvStore.new(File.join(@dir, "kv")).entries("page"))
  end

  def test_store_only_new_keeps_the_first_value
    assert_equal :created, @store.put("page", "a", 1, only_new: true)
    assert_equal :exists, @store.put("page", "a", 2, only_new: true)
    assert_equal 1, @store.fetch("page", "a")
  end

  def test_store_rejects_names_that_escape_the_directory
    assert_raises(KvStore::Invalid) { @store.put("../x", "a", 1) }
    assert_raises(KvStore::Invalid) { @store.put(".hidden", "a", 1) }
    assert_raises(KvStore::Invalid) { @store.put("ok", "a/b", 1) }
  end

  def test_store_caps_value_size
    assert_raises(KvStore::Invalid) { @store.put("page", "big", "x" * (KvStore::MAX_VALUE_BYTES + 1)) }
  end

  # --- HTTP -----------------------------------------------------------------

  def test_namespace_is_created_on_first_write
    status, _, body = call("PUT", "/kv/trivia/q1", body: { "ok" => true })
    assert_equal 201, status
    assert_equal({ "ok" => true }, body)

    _, _, body = call("GET", "/kv")
    assert_equal [{ "name" => "trivia", "keys" => 1 }], body["namespaces"]
  end

  def test_get_put_delete_a_key
    call("PUT", "/kv/n/k", body: [1, 2])
    assert_equal [200, [1, 2]], call("GET", "/kv/n/k").values_at(0, 2)
    assert_equal 200, call("PUT", "/kv/n/k", body: "new").first
    assert_equal 204, call("DELETE", "/kv/n/k").first
    assert_equal 404, call("GET", "/kv/n/k").first
    assert_equal 404, call("DELETE", "/kv/n/k").first
  end

  def test_unwritten_namespace_reads_as_empty
    assert_equal [200, {}], call("GET", "/kv/nothing").values_at(0, 2)
  end

  def test_if_none_match_refuses_to_overwrite
    call("PUT", "/kv/n/k", body: 1)
    status, = call("PUT", "/kv/n/k", body: 2, headers: { "HTTP_IF_NONE_MATCH" => "*" })
    assert_equal 412, status
    assert_equal 1, call("GET", "/kv/n/k")[2]
  end

  def test_post_only_new_is_append_only_and_returns_everything
    call("PUT", "/kv/n/q1", body: { "p" => 0 })
    status, _, body = call("POST", "/kv/n?only_new=1", body: { "q1" => { "p" => 3 }, "q2" => { "p" => 1 } })
    assert_equal 200, status
    assert_equal ["q2"], body["created"]
    assert_equal({ "q1" => { "p" => 0 }, "q2" => { "p" => 1 } }, body["entries"])
  end

  def test_post_without_only_new_overwrites
    call("PUT", "/kv/n/q1", body: 0)
    _, _, body = call("POST", "/kv/n", body: { "q1" => 5 })
    assert_equal ["q1"], body["updated"]
    assert_equal({ "q1" => 5 }, body["entries"])
  end

  def test_bad_requests
    assert_equal 400, @app.call(Rack::MockRequest.env_for("/kv/n/k", method: "PUT", input: "{nope",
                                                          "HTTP_AUTHORIZATION" => "Bearer test-token"))[0]
    assert_equal 422, call("PUT", "/kv/..x/k", body: 1).first
    assert_equal 422, call("POST", "/kv/n", body: [1]).first
    assert_equal 405, call("PATCH", "/kv/n/k", body: 1).first
    assert_equal 404, call("GET", "/kv/n/k/extra").first
  end

  def test_responses_are_not_cached
    _, headers, = call("GET", "/kv")
    assert_equal "no-store", headers["cache-control"]
  end

  # --- auth -----------------------------------------------------------------

  def test_requires_auth
    assert_equal 401, call("GET", "/kv", auth: nil).first
    assert_equal 401, call("PUT", "/kv/n/k", body: 1, auth: nil).first
    assert_nil @store.fetch("n", "k")
  end

  def test_session_cookie_works_from_the_same_origin
    headers = { "HTTP_SEC_FETCH_SITE" => "same-origin", "HTTP_ORIGIN" => "https://files.chiq.me" }
    assert_equal 201, call("PUT", "/kv/n/k", body: 1, auth: :cookie, headers: headers).first
    assert_equal 200, call("GET", "/kv/n", auth: :cookie, headers: { "HTTP_SEC_FETCH_SITE" => "same-origin" }).first
  end

  def test_session_cookie_is_refused_from_a_sibling_site
    sibling = { "HTTP_SEC_FETCH_SITE" => "same-site", "HTTP_ORIGIN" => "https://serve.chiq.me" }
    assert_equal 401, call("PUT", "/kv/n/k", body: 1, auth: :cookie, headers: sibling).first
    other_origin = { "HTTP_ORIGIN" => "https://serve.chiq.me" }
    assert_equal 401, call("POST", "/kv/n", body: { "k" => 1 }, auth: :cookie, headers: other_origin).first
    assert_nil @store.fetch("n", "k")
  end

  # --- pages need the login -------------------------------------------------

  def test_html_pages_redirect_to_login_with_next
    File.write(File.join(ENV["FILES_DIR"], "quiz.html"), "<p>hi</p>")
    status, headers, = @app.call(Rack::MockRequest.env_for("https://files.chiq.me/files/quiz.html"))
    assert_equal 303, status
    assert_equal "/login?next=%2Ffiles%2Fquiz.html", headers["location"]
  end

  def test_html_pages_are_served_with_the_cookie_or_a_token
    File.write(File.join(ENV["FILES_DIR"], "Quiz.HTM"), "<p>hi</p>")
    cookie = "#{Session::COOKIE}=#{@session.issue}"
    assert_equal 200, @app.call(Rack::MockRequest.env_for("/files/Quiz.HTM", "HTTP_COOKIE" => cookie))[0]
    assert_equal 200, @app.call(Rack::MockRequest.env_for("/files/Quiz.HTM", "HTTP_AUTHORIZATION" => "Bearer test-token"))[0]
    assert_equal 303, @app.call(Rack::MockRequest.env_for("/files/Quiz.HTM", method: "HEAD"))[0]
  end

  def test_other_files_stay_open
    File.write(File.join(ENV["FILES_DIR"], "app-manifest.plist"), "<plist/>")
    assert_equal 200, @app.call(Rack::MockRequest.env_for("/files/app-manifest.plist"))[0]
  end

  def test_login_page_carries_next_and_drops_foreign_ones
    _, _, chunks = @app.call(Rack::MockRequest.env_for("/login?next=%2Ffiles%2Fquiz.html"))
    assert_includes chunks.join, %(name="next" value="/files/quiz.html")
    _, _, chunks = @app.call(Rack::MockRequest.env_for("/login?next=%2F%2Fevil.example"))
    refute_includes chunks.join, %(name="next")
  end
end
