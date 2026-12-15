# frozen_string_literal: true

require "test_helper"

class NtfyTest < ActiveSupport::TestCase
  URL = "https://ntfy.example.com/secret-topic"

  test "posts the message to the topic, with the title, link and token as headers" do
    calls = []
    ntfy(token: "tk_abc", calls: calls).publish("New ticket #7", title: "Spool", click: "https://spool.test/tickets/7")

    uri, request = calls.sole
    assert_equal URL, uri.to_s
    assert_equal "POST", request.method
    assert_equal "/secret-topic", request.path
    assert_equal "New ticket #7", request.body
    assert_equal "Spool", request["Title"]
    assert_equal "https://spool.test/tickets/7", request["Click"]
    assert_equal "Bearer tk_abc", request["Authorization"]
  end

  test "an open topic gets no Authorization header, and no link is no Click header" do
    calls = []
    ntfy(token: "", calls: calls).publish("hello", title: "Spool")

    assert_nil calls.sole.last["Authorization"]
    assert_nil calls.sole.last["Click"]
  end

  test "an outage or rate limiting is worth retrying" do
    ["408", "429", "500", "503"].each do |code|
      error = assert_raises(Ntfy::Error) { ntfy(code: code).publish("hello", title: "Spool") }
      assert_not_kind_of Ntfy::Rejected, error, code
    end
  end

  # A redirect included: following one could carry the token somewhere else.
  test "a refusal is not" do
    ["301", "401", "403", "404"].each do |code|
      assert_raises(Ntfy::Rejected, code) { ntfy(code: code).publish("hello", title: "Spool") }
    end
  end

  test "a network failure is worth retrying" do
    [Errno::ECONNREFUSED, SocketError, Net::OpenTimeout, Net::ReadTimeout, EOFError, OpenSSL::SSL::SSLError].each do |klass|
      client = Ntfy.new(url: URL, transport: ->(*) { raise klass })
      error = assert_raises(Ntfy::Error) { client.publish("hello", title: "Spool") }
      assert_not_kind_of Ntfy::Rejected, error, klass.name
    end
  end

  # Knowing an open topic's URL is enough to read it, and errors go to Splat.
  test "a bad URL is refused without being quoted, in the error or its cause" do
    ["https://ntfy.sh", "https://ntfy.sh/", "secret-topic", "ftp://ntfy.sh/secret-topic", "https://ntfy.sh/secret topic"].each do |url|
      error = assert_raises(Ntfy::Rejected, url) { Ntfy.new(url: url) }
      assert_not_includes error.message, "secret"
      assert_nil error.cause
    end
  end

  test "an answer's error doesn't quote the URL either" do
    error = assert_raises(Ntfy::Rejected) { ntfy(code: "403").publish("hello", title: "Spool") }

    assert_not_includes error.message, "secret-topic"
  end

  test "configured by the URL alone" do
    with_env("SPOOL_NTFY_URL" => nil) { assert_not Ntfy.configured? }
    with_env("SPOOL_NTFY_URL" => "") { assert_not Ntfy.configured? }
    with_env("SPOOL_NTFY_URL" => URL) { assert Ntfy.configured? }
  end

  private

  def ntfy(code: "200", token: nil, calls: [])
    response = Net::HTTPResponse::CODE_TO_OBJ.fetch(code).new("1.1", code, "")
    Ntfy.new(url: URL, token: token, transport: ->(uri, request) {
      calls << [uri, request]
      response
    })
  end
end
