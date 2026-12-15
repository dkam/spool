# frozen_string_literal: true

require "test_helper"

# Where an agent's pushes go. What matters: the database holds neither half of
# it in the clear, a saved token is never sent to a different server, and one
# that can't be decrypted is a topic to set again rather than an error.
class PushTopicTest < ActiveSupport::TestCase
  URL = "https://ntfy.example.com/secret-topic"

  setup do
    @agent = Agent.create!(oidc_sub: "agent-1", email: "sam@spool.test", name: "Sam")
  end

  test "both halves are encrypted in the database" do
    save(URL, "tk_abc")

    stored = PushTopic.connection.select_rows("SELECT url, token FROM push_topics").sole.join
    assert_not_includes stored, "secret-topic"
    assert_not_includes stored, "ntfy.example.com"
    assert_not_includes stored, "tk_abc"
    assert_equal [URL, "tk_abc"], topic.then { |t| [t.url, t.token] }
  end

  test "spaces around either half are dropped, and no token is none" do
    save(" #{URL}\n", " ")

    assert_equal [URL, nil], topic.then { |t| [t.url, t.token] }
  end

  test "a blank token keeps the saved one, for another topic on the same server" do
    save(URL, "tk_abc")
    save("https://ntfy.example.com/another", "")

    assert_equal ["https://ntfy.example.com/another", "tk_abc"], topic.then { |t| [t.url, t.token] }
  end

  test "a saved token isn't sent to another server, nor over plain http" do
    ["https://ntfy.elsewhere.example/topic", "http://ntfy.example.com/topic", "https://ntfy.example.com:8443/topic"].each do |url|
      save(URL, "tk_abc")
      save(url, "")

      assert_equal [url, nil], topic.then { |t| [t.url, t.token] }
    end
  end

  test "a URL that isn't a topic's, or a token that can't go in a header, isn't saved" do
    ["", "https://ntfy.sh", "ftp://ntfy.sh/topic", "javascript:alert(1)"].each { |url| assert_not save(url, nil), url }
    assert_not save(URL, "tk_abc\r\nX-Other: 1")

    assert_equal 0, PushTopic.count
  end

  # What changing SECRET_KEY_BASE does to every saved topic.
  test "one that can't be decrypted counts as not set, and is replaced by the next one saved" do
    save(URL, "tk_abc")
    PushTopic.connection.execute("UPDATE push_topics SET url = 'not ciphertext'")

    assert_empty PushTopic.active
    assert_not topic.persisted?

    assert save("https://ntfy.example.com/again", nil)
    assert_equal "https://ntfy.example.com/again", PushTopic.sole.url
  end

  test "an agent who is deleted takes theirs with them" do
    save(URL, nil)
    @agent.destroy!

    assert_equal 0, PushTopic.count
  end

  private

  def topic = PushTopic.for(@agent)

  def save(url, token) = topic.update_from_form(url: url, token: token)
end
