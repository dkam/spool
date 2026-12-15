# frozen_string_literal: true

require "test_helper"

# The MCP tools, called directly as classes. The stdio transport and JSON-RPC
# framing are the gem's to test; what is Spool's is that each tool speaks the
# UI's vocabulary, narrows like the inbox does, and writes through the same
# supported paths as the controllers.
#
# Note the server's schema validation (bad enum values, missing required
# arguments) only runs on the transport path — a direct .call bypasses it, so
# these tests exercise the tools' own error handling too.
class SpoolMcpTest < ActiveSupport::TestCase
  setup do
    @customer = Customer.create!(email: "dana@fieldworks.co", name: "Dana Whitmore")
    @agent = Agent.create!(oidc_sub: "agent-1", email: "sam@spool.test", name: "Sam")

    @open = Ticket.create!(
      customer: @customer, subject: "Outbox stuck", state: "open",
      last_activity_at: 10.minutes.ago
    )
    @closed = Ticket.create!(
      customer: @customer, subject: "A closed one", state: "closed",
      last_activity_at: 2.days.ago
    )

    @inbound = Message.create!(
      ticket: @open, direction: "inbound", message_id: "<in-1@fieldworks.co>",
      from_name: "Dana Whitmore", from_email: "dana@fieldworks.co",
      sent_at: 10.minutes.ago,
      body: JSON.generate({"text" => "Nothing leaves the outbox.", "html" => nil}),
      body_excerpt: "Nothing leaves the outbox."
    )
  end

  # Every tool returns a Response whose single content item is JSON (or a bare
  # error message when isError is set).
  def payload(response)
    JSON.parse(response.content.first[:text], symbolize_names: true)
  end

  test "list_tickets defaults to open, the same default as the inbox" do
    result = payload(SpoolMcp::ListTickets.call)

    ids = result[:tickets].map { |t| t[:id] }
    assert_includes ids, @open.id
    assert_not_includes ids, @closed.id
  end

  test "list_tickets previews the latest message and speaks the UI's state words" do
    row = payload(SpoolMcp::ListTickets.call).fetch(:tickets).find { |t| t[:id] == @open.id }

    assert_equal "open", row[:state]
    assert_equal "Nothing leaves the outbox.", row[:preview]
    assert_equal "dana@fieldworks.co", row.dig(:customer, :email)
  end

  test "list_tickets waiting means the pending column" do
    @open.update!(state: "pending")

    result = payload(SpoolMcp::ListTickets.call(state: "waiting"))

    assert_equal [@open.id], result[:tickets].map { |t| t[:id] }
    assert_equal "waiting", result[:tickets].first[:state]
  end

  test "list_tickets narrows by search and previews the message that matched" do
    Message.create!(
      ticket: @open, direction: "inbound", message_id: "<in-2@fieldworks.co>",
      from_email: "dana@fieldworks.co", sent_at: 1.minute.ago,
      body: JSON.generate({"text" => "Thanks, that worked.", "html" => nil}),
      body_excerpt: "Thanks, that worked."
    )

    result = payload(SpoolMcp::ListTickets.call(q: "outbox", state: "all"))

    assert_equal [@open.id], result[:tickets].map { |t| t[:id] }
    # The hit, not the newest message — otherwise you can't see why it matched.
    assert_equal "Nothing leaves the outbox.", result[:tickets].first[:preview]
  end

  test "list_tickets by assignee email, and an unknown email is an error not an empty list" do
    @open.update!(assignee: @agent)

    result = payload(SpoolMcp::ListTickets.call(assignee: "sam@spool.test"))
    assert_equal [@open.id], result[:tickets].map { |t| t[:id] }

    response = SpoolMcp::ListTickets.call(assignee: "nobody@spool.test")
    assert response.error?
    assert_match "nobody@spool.test", response.content.first[:text]
  end

  test "get_ticket returns the thread oldest first with notes marked" do
    ApplicationRecord.writing do
      Message.compose!(ticket: @open, agent: @agent, text: "Checking the relay logs.", direction: "note")
    end

    result = payload(SpoolMcp::GetTicket.call(id: @open.id))

    assert_equal %w[inbound note], result[:messages].map { |m| m[:direction] }
    assert_equal "dana@fieldworks.co", result[:messages].first.dig(:from, :email)
    assert_equal "Nothing leaves the outbox.", result[:messages].first[:body]
    assert_equal "sam@spool.test", result[:messages].last.dig(:from, :email)
  end

  test "get_ticket says when a reply will never go, and why" do
    reply = ApplicationRecord.writing { Message.compose!(ticket: @open, agent: @agent, text: "Fixed it.") }
    reply.update!(delivery_failed_at: Time.utc(2026, 11, 23, 4, 43, 3), delivery_error: "550 5.1.1 User unknown")

    row = payload(SpoolMcp::GetTicket.call(id: @open.id))[:messages].last

    assert_nil row[:delivered_at]
    assert_equal "2026-11-23T04:43:03Z", row[:delivery_failed_at]
    assert_equal "550 5.1.1 User unknown", row[:delivery_error]
  end

  test "get_ticket with an unknown id is an error response, not an exception" do
    response = SpoolMcp::GetTicket.call(id: 999_999)

    assert response.error?
    assert_match "999999", response.content.first[:text]
  end

  test "add_note goes through compose!, leaves state alone, and signs as the stand-in by default" do
    result = payload(SpoolMcp::AddNote.call(ticket_id: @open.id, text: "Seen this before — DNS."))

    note = Message.find(result[:message_id])
    assert note.note?
    assert_equal "mcp@localhost", note.agent.email
    assert_equal "open", @open.reload.state
  end

  test "a named agent must exist — writes never provision colleagues" do
    response = SpoolMcp::AddNote.call(ticket_id: @open.id, text: "x", agent_email: "typo@spool.test")

    assert response.error?
    assert_no_difference "Agent.count" do
      SpoolMcp::AddNote.call(ticket_id: @open.id, text: "x", agent_email: "typo@spool.test")
    end
  end

  # Over HTTP the server is built with the token's agent in its context (see
  # McpController), and that agent is the author — agent_email can't pick
  # someone else. Called directly, as the stdio server does, there is none.
  test "a connected agent writes as itself" do
    result = payload(SpoolMcp::ReplyToTicket.call(ticket_id: @open.id, text: "On it.",
      server_context: {agent: @agent}))

    assert_equal "sam@spool.test", Message.find(result[:message_id]).agent.email
  end

  test "a connected agent can't sign as a colleague" do
    Agent.create!(oidc_sub: "agent-2", email: "lee@spool.test")

    assert_no_difference "Message.count" do
      response = SpoolMcp::AddNote.call(ticket_id: @open.id, text: "x", agent_email: "lee@spool.test",
        server_context: {agent: @agent})
      assert response.error?
    end
  end

  test "reply_to_ticket records an outbound reply and hands the ball to the customer" do
    result = payload(
      SpoolMcp::ReplyToTicket.call(ticket_id: @open.id, text: "Fixed — try again?", agent_email: "sam@spool.test")
    )

    message = Message.find(result[:message_id])
    assert message.outbound?
    assert_equal @inbound.message_id, message.in_reply_to
    assert_equal "waiting", result[:state]
    # No outbound transport is configured in test, and the tool says so out loud.
    assert_match(/not configured/, result[:delivery])
    assert_equal "pending", @open.reload.state
  end

  test "give_up_reply stops a stuck reply, signed by the connected agent" do
    reply = ApplicationRecord.writing { Message.compose!(ticket: @open, agent: @agent, text: "Hello?") }

    result = payload(SpoolMcp::GiveUpReply.call(message_id: reply.id, server_context: {agent: @agent}))

    assert_equal reply.id, result[:message_id]
    assert_equal @open.id, result[:ticket_id]
    assert_equal "Given up by Sam", result[:delivery_error]
    assert reply.reload.undeliverable?
  end

  test "give_up_reply refuses anything that isn't a reply still waiting to go" do
    note = ApplicationRecord.writing { Message.compose!(ticket: @open, agent: @agent, text: "x", direction: "note") }

    [note.id, @inbound.id, 999_999].each do |id|
      response = SpoolMcp::GiveUpReply.call(message_id: id, server_context: {agent: @agent})
      assert response.error?, "message #{id}"
    end
    assert_not note.reload.undeliverable?
  end

  test "update_ticket closes, assigns and unassigns in UI vocabulary" do
    result = payload(SpoolMcp::UpdateTicket.call(id: @open.id, state: "closed", assignee: "sam@spool.test"))
    assert_equal "closed", result[:state]
    assert_equal "sam@spool.test", result[:assignee]
    assert_equal "closed", @open.reload.state

    result = payload(SpoolMcp::UpdateTicket.call(id: @open.id, assignee: "unassigned"))
    assert_nil result[:assignee]
    assert_nil @open.reload.assignee_id
  end

  test "update_ticket rejects a state outside the vocabulary" do
    # The transport's schema validation catches this for real clients; a direct
    # call has to be caught by the tool itself.
    response = SpoolMcp::UpdateTicket.call(id: @open.id, state: "pending")

    assert response.error?
    assert_equal "open", @open.reload.state
  end

  test "update_ticket with nothing to change says so" do
    response = SpoolMcp::UpdateTicket.call(id: @open.id)

    assert response.error?
  end

  test "list_tickets hides spam like the inbox does, and the tag parameter is the way in" do
    @open.mark_spam!

    assert_empty payload(SpoolMcp::ListTickets.call)[:tickets]
    assert_empty payload(SpoolMcp::ListTickets.call(state: "all"))[:tickets]
      .reject { |t| t[:id] == @closed.id }

    rows = payload(SpoolMcp::ListTickets.call(tag: "spam"))[:tickets]
    assert_equal [@open.id], rows.map { |t| t[:id] }
    assert_equal ["spam"], rows.first[:tags]
  end

  test "update_ticket tagging spam blocks the sender; removing it unblocks" do
    result = payload(SpoolMcp::UpdateTicket.call(id: @open.id, add_tags: ["spam"]))

    assert_equal ["spam"], result[:tags]
    assert @customer.reload.blocked?

    result = payload(SpoolMcp::UpdateTicket.call(id: @open.id, remove_tags: ["spam"]))

    assert_nil result[:tags]
    assert_not @customer.reload.blocked?
  end

  test "update_ticket plain tags are labels only and never touch the customer" do
    result = payload(SpoolMcp::UpdateTicket.call(id: @open.id, add_tags: ["Billing"]))

    assert_equal ["billing"], result[:tags], "names are normalised to lowercase"
    assert_not @customer.reload.blocked?
  end

  test "the server registers every tool" do
    tools = SpoolMcp.server.tools.keys

    assert_equal %w[add_note get_ticket give_up_reply list_tickets mail_status reply_to_ticket update_ticket], tools.sort
  end

  # --- mail_status -----------------------------------------------------------

  # What mail_status is for: an email someone expected that never showed up.
  test "mail_status answers why an email isn't in Spool" do
    DroppedMail.create!(kind: "rejected", reason: "precedence: bulk", message_id: "<news@vendor.test>",
      from_email: "news@vendor.test", subject: "August deals", received_at: Time.utc(2026, 9, 30, 3, 8, 44))
    DroppedMail.create!(kind: "failed", reason: "ActiveRecord::StatementTimeout: database is locked",
      message_id: "<lost@example.com>", received_at: Time.utc(2026, 9, 30, 4))

    result = with_env("SPOOL_JMAP_TOKEN" => "t", "SPOOL_JMAP_FOLDER" => nil) do
      IngestCursor.advance("jmap:Spool", Jmap::Poller::Cursor.new("2026-09-30T05:00:00Z", ["M1"]).dump)
      IngestCursor.polled!("jmap:Spool", at: 2.hours.ago)

      stubbing(Ingest::Tuber, :reachable?, -> { false }) { payload(SpoolMcp::MailStatus.call) }
    end

    assert_equal false, result[:ok]
    assert_equal %w[polling failed], result[:problems].map { |p| p[:key] }
    assert_equal "2026-09-30T05:00:00Z", result.dig(:polling, :read_up_to)
    assert_equal "unreachable", result[:queues]
    assert_equal "<lost@example.com>", result[:failed].sole[:message_id]
    assert_equal "2026-09-30T04:00:00Z", result[:failed].sole[:received_at]
    assert_equal "precedence: bulk", result[:rejected].sole[:reason]
    assert_equal "August deals", result[:rejected].sole[:subject]
    assert_equal @inbound.ticket_id, result.dig(:last_ingested, :ticket_id)
  end

  # A refused reply isn't waiting for anything, so it isn't "undelivered";
  # it's listed on its own, with the reason, for "why didn't they get it?".
  test "mail_status lists replies that will never go apart from ones still waiting" do
    waiting, refused = ApplicationRecord.writing do
      [Message.compose!(ticket: @open, agent: @agent, text: "Waiting."),
        Message.compose!(ticket: @open, agent: @agent, text: "Refused.")]
    end
    waiting.update!(sent_at: 1.hour.ago)
    refused.update!(sent_at: 1.hour.ago, delivery_failed_at: 59.minutes.ago, delivery_error: "550 5.1.1 User unknown")

    result = stubbing(Ingest::Tuber, :reachable?, -> { false }) { payload(SpoolMcp::MailStatus.call) }

    assert_equal [waiting.id], result[:undelivered].map { |m| m[:message_id] }
    undeliverable = result[:undeliverable].sole
    assert_equal refused.id, undeliverable[:message_id]
    assert_equal @open.id, undeliverable[:ticket_id]
    assert_equal "550 5.1.1 User unknown", undeliverable[:error]
  end

  # The difference between "wait" and "run the backfill".
  test "mail_status says whether an undelivered reply is still queued" do
    retrying, dropped = ApplicationRecord.writing do
      [Message.compose!(ticket: @open, agent: @agent, text: "Retrying."),
        Message.compose!(ticket: @open, agent: @agent, text: "Dropped.")]
    end
    [retrying, dropped].each { |m| m.update!(sent_at: 1.hour.ago) }
    states = {"outbound-#{retrying.id}" => "delayed", "outbound-#{dropped.id}" => nil}

    result = with_queue(idp_states: states) { payload(SpoolMcp::MailStatus.call) }
    assert_equal({retrying.id => "delayed", dropped.id => "not queued"},
      result[:undelivered].to_h { |m| [m[:message_id], m[:queue_state]] })

    # Tuber couldn't say, which isn't the same as "not queued".
    result = with_queue(idp_states: {}) { payload(SpoolMcp::MailStatus.call) }
    assert_equal 2, result[:undelivered].size
    assert(result[:undelivered].none? { |m| m.key?(:queue_state) })
  end

  def with_queue(idp_states:, &block)
    stubbing(Ingest::Tuber, :reachable?, -> { true }) do
      stubbing(Ingest::Tuber, :queue_depths, -> { {} }) do
        stubbing(Ingest::Tuber, :idp_states, ->(_tube, _keys) { idp_states }, &block)
      end
    end
  end

  test "mail_status is ok when mail is moving" do
    result = with_env("SPOOL_JMAP_TOKEN" => "t", "SPOOL_JMAP_FOLDER" => nil) do
      IngestCursor.polled!("jmap:Spool")

      stubbing(Ingest::Tuber, :reachable?, -> { true }) do
        stubbing(Ingest::Tuber, :queue_depths, -> { {"spool.inbound" => {ready: 0, reserved: 0, buried: 0, delayed: 0}} }) do
          payload(SpoolMcp::MailStatus.call)
        end
      end
    end

    assert result[:ok]
    assert_empty result[:problems]
    assert_equal 0, result.dig(:queues, :"spool.inbound", :buried)
  end
end
