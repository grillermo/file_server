# frozen_string_literal: true

ENV["AUTH_TOKEN"] = "test-token"

require "minitest/autorun"
require "fileutils"
require "rack"
require "rack/mock_request"
require "tmpdir"
require_relative "../app"

class PinsTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("file_server-pins-")
    ENV["FILES_DIR"] = File.join(@dir, "files")
    ENV["DEMOS_DIR"] = File.join(@dir, "demos")
    FileUtils.mkdir_p(ENV["FILES_DIR"])
    @session = Session.new(secret: "s" * 64)
    @pins = Pins.new(File.join(@dir, "pins.json"))
    @app = FileServerApp.new(tokens: TokenStore.new(File.join(@dir, "tokens.json")), session: @session, pins: @pins)
  end

  def teardown
    ENV.delete("FILES_DIR")
    ENV.delete("DEMOS_DIR")
    FileUtils.remove_entry(@dir)
  end

  def request(method, path, params = {}, cookie: nil, token: nil)
    env = Rack::MockRequest.env_for("http://files.example#{path}", method: method, params: params)
    env["HTTP_COOKIE"] = "#{Session::COOKIE}=#{cookie}" if cookie
    env["HTTP_AUTHORIZATION"] = "Bearer #{token}" if token
    @app.call(env)
  end

  def listing
    chunks = []
    request("GET", "/index", cookie: @session.issue)[2].each { |chunk| chunks << chunk }
    chunks.join
  end

  def stored(name, mtime)
    path = File.join(ENV["FILES_DIR"], name)
    File.write(path, name)
    File.utime(mtime, mtime, path)
  end

  # --- store -------------------------------------------------------------

  def test_store_keeps_newest_pin_first_without_duplicates
    @pins.pin("a")
    @pins.pin("b")
    @pins.pin("a")

    assert_equal %w[a b], @pins.list
    @pins.unpin("a")
    assert_equal %w[b], @pins.list
  end

  def test_store_tolerates_a_missing_or_corrupt_file
    assert_equal [], @pins.list
    File.write(File.join(@dir, "pins.json"), "{nope")
    assert_equal [], @pins.list
  end

  # --- routes ------------------------------------------------------------

  def test_pin_needs_a_login
    stored("a.txt", Time.now)
    assert_equal 401, request("POST", "/pin", { "name" => "a.txt" }).first
    assert_empty @pins.list
  end

  def test_pin_with_a_cookie_redirects_to_the_listing
    stored("a.txt", Time.now)
    status, headers, = request("POST", "/pin", { "name" => "a.txt" }, cookie: @session.issue)

    assert_equal 303, status
    assert_equal "/index", headers["location"]
    assert_equal ["a.txt"], @pins.list
  end

  def test_pin_with_a_bearer_token_and_unpin
    stored("a.txt", Time.now)
    request("POST", "/pin", { "name" => "a.txt" }, token: "test-token")
    assert_equal ["a.txt"], @pins.list

    request("POST", "/unpin", { "name" => "a.txt" }, token: "test-token")
    assert_empty @pins.list
  end

  def test_pinning_a_missing_or_hidden_file_is_not_found
    stored(".env", Time.now)
    stored("mcp.html", Time.now)
    assert_equal 404, request("POST", "/pin", { "name" => "nope.txt" }, token: "test-token").first
    assert_equal 404, request("POST", "/pin", { "name" => ".env" }, token: "test-token").first
    assert_equal 404, request("POST", "/pin", { "name" => "mcp.html" }, token: "test-token").first
    assert_empty @pins.list
  end

  def test_pin_strips_directories_from_the_name
    stored("a.txt", Time.now)
    request("POST", "/pin", { "name" => "../../files/a.txt" }, token: "test-token")
    assert_equal ["a.txt"], @pins.list
  end

  # --- listing -----------------------------------------------------------

  def test_pinned_file_moves_above_newer_files
    stored("old.txt", Time.now - 90 * 86_400)
    stored("new.txt", Time.now)
    @pins.pin("old.txt")
    html = listing

    assert_includes html, ">Pinned<"
    assert_operator html.index("old.txt"), :<, html.index("new.txt")
    assert_equal 1, html.scan(%(data-name="old.txt")).size, "a pinned file is listed once"
    assert_includes html, %(action="/unpin")
    refute_includes html, "6+ months ago"
  end

  def test_unpinned_listing_has_no_pinned_section_and_offers_pin
    stored("a.txt", Time.now)
    html = listing

    refute_includes html, ">Pinned<"
    assert_includes html, %(action="/pin")
    assert_includes html, %(aria-label="Pin a.txt")
  end

  def test_pins_of_deleted_files_are_ignored
    @pins.pin("gone.txt")
    stored("a.txt", Time.now)

    refute_includes listing, ">Pinned<"
  end

  def test_pins_are_ordered_newest_pin_first
    stored("a.txt", Time.now)
    stored("b.txt", Time.now)
    @pins.pin("a.txt")
    @pins.pin("b.txt")
    html = listing

    assert_operator html.index(%(data-name="b.txt")), :<, html.index(%(data-name="a.txt"))
  end
end
