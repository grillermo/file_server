# frozen_string_literal: true

ENV["AUTH_TOKEN"] = "test-token"

require "minitest/autorun"
require "fileutils"
require "rack"
require "rack/mock_request"
require "tmpdir"
require_relative "../app"

class InstallPageTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("file_server-install-")
    ENV["FILES_DIR"] = File.join(@dir, "files")
    ENV["PINS_FILE"] = File.join(@dir, "pins.json")
    ENV["KV_DIR"] = File.join(@dir, "kv")
    FileUtils.mkdir_p(ENV["FILES_DIR"])
    @now = Time.at(1_000_000)
    @otp = Otp.new(notifier: ->(_text) {}, clock: -> { @now })
    @tokens = TokenStore.new(File.join(@dir, "tokens.json"))
    @app = FileServerApp.new(otp: @otp, tokens: @tokens)
  end

  def teardown
    ENV.delete("FILES_DIR")
    ENV.delete("PINS_FILE")
    ENV.delete("KV_DIR")
    FileUtils.remove_entry(@dir)
  end

  def write(name, body)
    File.write(File.join(ENV.fetch("FILES_DIR"), name), body)
  end

  def test_install_pages_are_served_without_login
    write("hotd0g-install.html", "<h1>install</h1>")

    status, headers, = @app.call(Rack::MockRequest.env_for("http://files.example/files/hotd0g-install.html"))

    assert_equal 200, status
    assert_equal "text/html", headers["content-type"]
  end

  def test_install_page_pattern_matches_other_apps
    write("my-claude-usage-install.html", "<h1>install</h1>")

    status, = @app.call(Rack::MockRequest.env_for("http://files.example/files/my-claude-usage-install.html"))

    assert_equal 200, status
  end

  def test_other_html_pages_still_require_login
    write("report.html", "<h1>report</h1>")

    status, headers, = @app.call(Rack::MockRequest.env_for("http://files.example/files/report.html"))

    assert_equal 303, status
    assert_match(%r{/login\?}, headers["location"])
  end
end
