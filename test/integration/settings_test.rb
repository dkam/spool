# frozen_string_literal: true

require "test_helper"

# The settings screen. The MCP token: make one, see it once, rotate it, revoke
# it. The ntfy topic: save it, test it, turn it off. Runs in open mode, as the
# stand-in development agent.
class SettingsTest < ActionDispatch::IntegrationTest
  setup do
    # Created up front for the same reason as in UiFlowsTest: the lazy
    # provisioning write would land on a GET.
    @agent = Agent.find_or_create_by!(oidc_sub: "dev-open-mode") do |a|
      a.email = ENV.fetch("SPOOL_DEV_AGENT_EMAIL", "dev@localhost")
      a.name = "Development Agent"
    end
  end

  def shown_token
    css_select("[data-mcp-token]").first&.text&.strip
  end

  test "the header links to settings" do
    get root_path
    follow_redirect!

    assert_select "header a[href=?]", settings_path, text: "Settings"
  end

  test "with no token, settings offers to make one and says where the endpoint is" do
    get settings_path

    assert_response :success
    assert_select "h1", "Settings"
    assert_match mcp_url, response.body
    assert_select "form[action=?] button", settings_mcp_token_path, text: /Generate token/
    assert_nil shown_token
  end

  test "a new token is shown once, with the command that uses it" do
    post settings_mcp_token_path
    assert_redirected_to settings_path
    follow_redirect!

    token = shown_token
    assert_match(/\Aspool_/, token)
    assert_equal @agent, McpToken.authenticate(token)&.agent
    assert_select "[data-mcp-command]", text: /claude mcp add --transport http .*#{Regexp.escape(mcp_url)}.*Bearer #{token}/m

    # Turbo would otherwise keep a snapshot of this page, token and all, and
    # show it again on Back.
    assert_select "meta[name=turbo-cache-control][content=no-cache]"

    get settings_path
    assert_nil shown_token, "the token is not shown a second time"
    assert_select "form[action=?] button", settings_mcp_token_path, text: /Rotate/
  end

  test "rotating replaces the token and the old one stops working" do
    old = McpToken.issue!(@agent)

    post settings_mcp_token_path
    follow_redirect!

    assert_nil McpToken.authenticate(old)
    assert_equal @agent, McpToken.authenticate(shown_token)&.agent
  end

  test "revoking leaves no token" do
    old = McpToken.issue!(@agent)

    delete settings_mcp_token_path
    assert_redirected_to settings_path
    follow_redirect!

    assert_nil McpToken.authenticate(old)
    assert_nil @agent.reload.mcp_token
    assert_select "form[action=?] button", settings_mcp_token_path, text: /Generate token/
  end

  test "settings says when the token was last used" do
    plaintext = McpToken.issue!(@agent)
    McpToken.authenticate(plaintext)

    get settings_path

    assert_select "[data-mcp-last-used]", text: "just now"
  end

  # --- notifications -------------------------------------------------------

  TOPIC = "https://ntfy.example.com/secret-topic"

  test "with no topic, settings asks for one and has nothing to test or turn off" do
    get settings_path

    assert_select "form[action=?] input[type=url]", settings_push_topic_path
    assert_select "form[action=?]", test_settings_push_topic_path, count: 0
    assert_select "button", text: "Turn off", count: 0
  end

  test "saving a topic shows its address again, but never its token" do
    save_topic(TOPIC, "tk_abc")
    assert_redirected_to settings_path
    follow_redirect!

    assert_equal [TOPIC, "tk_abc"], @agent.reload.push_topic.then { |t| [t.url, t.token] }
    assert_select "input[type=url][value=?]", TOPIC
    assert_select "input[type=password][value]", count: 0
    assert_select "input[type=password][placeholder*=?]", "Saved"
    assert_not_includes response.body, "tk_abc"
  end

  test "a bad topic is refused, and the page says why and keeps what was typed" do
    save_topic("https://ntfy.sh", "two words")

    assert_response :unprocessable_content
    assert_select "[data-push-topic-error]", text: /The topic URL isn't a topic's address/
    assert_select "[data-push-topic-error]", text: /The access token can't contain spaces/
    assert_select "input[type=url][value=?]", "https://ntfy.sh"
    assert_not_includes response.body, "two words"
    assert_nil @agent.reload.push_topic
  end

  test "a topic belongs to the agent who saved it" do
    other = Agent.create!(oidc_sub: "lee", email: "lee@spool.test")
    PushTopic.create!(agent: other, url: "https://ntfy.example.com/lee")

    get settings_path
    assert_not_includes response.body, "ntfy.example.com/lee"

    delete settings_push_topic_path
    assert_equal "https://ntfy.example.com/lee", other.reload.push_topic.url
  end

  test "a test push goes to the saved topic, with its token" do
    save_topic(TOPIC, "tk_abc")

    uri, request = answering("200") { post test_settings_push_topic_path }.sole
    follow_redirect!

    assert_equal TOPIC, uri.to_s
    assert_equal "Bearer tk_abc", request["Authorization"]
    assert_equal root_url, request["Click"]
    assert_match "Test sent", response.body
  end

  test "a refused test says why, without quoting the topic" do
    save_topic(TOPIC, nil)

    answering("403") { post test_settings_push_topic_path }

    assert_match(/wasn't sent: ntfy answered 403/, flash[:alert])
    assert_not_includes flash[:alert], "secret-topic"
    follow_redirect!
    assert_select "p.text-accent", text: /ntfy answered 403/
  end

  test "there is nothing to test before a topic is saved" do
    assert_empty answering("200") { post test_settings_push_topic_path }

    assert_equal "Save a topic first.", flash[:alert]
  end

  test "turning it off forgets the topic" do
    save_topic(TOPIC, "tk_abc")

    delete settings_push_topic_path
    follow_redirect!

    assert_nil @agent.reload.push_topic
    assert_select "input[type=url][value]", count: 0
  end

  test "neither half of a topic reaches the log" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    logged = filter.filter("push_topic" => {"url" => TOPIC, "token" => "tk_abc"}, "url" => "kept")

    assert_equal({"push_topic" => {"url" => "[FILTERED]", "token" => "[FILTERED]"}, "url" => "kept"}, logged)
  end

  private

  def save_topic(url, token)
    patch settings_push_topic_path, params: {push_topic: {url: url, token: token}}
  end

  # Runs the block with ntfy answering `code`, and returns what it was sent.
  def answering(code)
    sent = []
    response = Net::HTTPResponse::CODE_TO_OBJ.fetch(code).new("1.1", code, "")
    transport = ->(*request) {
      sent << request
      response
    }
    real = Ntfy.method(:new)
    stubbing(Ntfy, :new, ->(**given) { real.call(**given, transport: transport) }) { yield }
    sent
  end
end
