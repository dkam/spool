# frozen_string_literal: true

require "test_helper"
require_relative "../support/sentry_configured"

class NewMessagePushJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper
  include SentryConfigured

  URL = "https://ntfy.example.com/topic"

  OIDC = {
    "OIDC_CLIENT_ID" => "spool",
    "OIDC_CLIENT_SECRET" => "secret",
    "OIDC_DISCOVERY_URL" => "https://clinch.example.com"
  }.freeze

  setup do
    @agent = Agent.create!(oidc_sub: "agent-1", email: "sam@spool.test", name: "Sam")
    @topic = PushTopic.create!(agent: @agent, url: URL)
  end

  # The app's adapter is tuber in every environment, tests included.
  def queue_adapter_for_test = ActiveJob::QueueAdapters::TestAdapter.new

  # --- what gets queued ----------------------------------------------------

  test "a new ticket and a customer's reply each queue a push" do
    ticket = nil
    assert_enqueued_jobs(1, only: NewMessagePushJob) { ticket = ingest(:new_ticket).ticket }
    outbound_reply(ticket, "<spool-outbound-0001@spool.test>")
    assert_enqueued_jobs(1, only: NewMessagePushJob) { ingest(:reply_in_reply_to) }
  end

  test "the same message delivered twice queues one push" do
    assert_enqueued_jobs(1, only: NewMessagePushJob) { 2.times { ingest(:new_ticket) } }
  end

  test "mail that is turned away queues nothing" do
    assert_no_enqueued_jobs { assert ingest(:auto_reply).rejected? }
  end

  test "a blocked sender queues nothing" do
    Customer.create!(email: "ada@example.com").block!

    assert_no_enqueued_jobs { assert ingest(:new_ticket).created? }
  end

  test "no topic, no push" do
    @topic.destroy!

    assert_no_enqueued_jobs { assert ingest(:new_ticket).created? }
  end

  test "each agent's topic gets its own push, and a shared one gets one" do
    other = PushTopic.create!(agent: agent("lee"), url: "https://ntfy.example.com/lee")
    PushTopic.create!(agent: agent("kim"), url: URL)

    ingest(:new_ticket)

    assert_equal [@topic, other], enqueued_jobs.map { |job| ActiveJob::Arguments.deserialize(job["arguments"]).last }
  end

  test "an agent taken off the allowlist gets no more pushes" do
    with_env(OIDC.merge("SPOOL_ALLOWED_USERS" => "lee@spool.test")) do
      assert_no_enqueued_jobs { assert ingest(:new_ticket).created? }
    end
  end

  # Reading a folder from its beginning would otherwise push once for every
  # message in it.
  test "a backlog queues nothing, going by the mailbox's date" do
    assert_no_enqueued_jobs { assert ingest(:new_ticket, received_at: 25.hours.ago.utc.iso8601).created? }
  end

  # The fixture's Date header is months old. A sender's wrong clock must not
  # silence their mail.
  test "mail the mailbox has just received queues a push, whatever its Date header" do
    assert_enqueued_jobs(1) { ingest(:new_ticket, received_at: 1.hour.ago.utc.iso8601) }
  end

  # The consumer retries an ingest that raises, so a down queue here would turn
  # a message that is safely stored into a failure.
  test "failing to queue a push doesn't fail the ingest, and is reported" do
    with_sentry_configured do
      stubbing(NewMessagePushJob, :perform_later, ->(*) { raise Errno::ECONNREFUSED }) do
        assert ingest(:new_ticket).created?
      end

      assert_equal "ntfy", sentry_events.sole.tags[:service]
    end
  end

  # --- what it says --------------------------------------------------------

  test "a new ticket's push names the ticket and links to the message" do
    message = ingest(:new_ticket).message

    push = pushes { NewMessagePushJob.perform_now(message, @topic) }.sole

    assert_equal "New ticket ##{message.ticket_id}", push.body
    assert_equal "Spool", push["Title"]
    assert_equal "http://spool.test/tickets/#{message.ticket_id}#message-#{message.id}", push["Click"]
  end

  test "a reply's push says so" do
    ticket = ingest(:new_ticket).ticket
    outbound_reply(ticket, "<spool-outbound-0001@spool.test>")
    reply = ingest(:reply_in_reply_to).message

    assert_equal "Reply on ##{ticket.id}", pushes { NewMessagePushJob.perform_now(reply, @topic) }.sole.body
  end

  test "nothing about the customer or what they wrote is in it" do
    message = ingest(:new_ticket).message

    push = pushes { NewMessagePushJob.perform_now(message, @topic) }.sole
    sent = [push.body, *push.to_hash.values.flatten].join(" ")

    ["ada", "lovelace", "printer", "fire"].each { |word| assert_not_includes sent.downcase, word }
  end

  test "without SPOOL_HOST it goes out with no link" do
    message = ingest(:new_ticket).message

    assert_nil pushes("SPOOL_HOST" => nil) { NewMessagePushJob.perform_now(message, @topic) }.sole["Click"]
  end

  test "a ticket marked as spam since it was queued isn't pushed" do
    message = ingest(:new_ticket).message
    message.ticket.mark_spam!

    assert_empty pushes { NewMessagePushJob.perform_now(message, @topic) }
  end

  test "pushes stop for an agent taken off the allowlist, or who turned them off, since it was queued" do
    message = ingest(:new_ticket).message

    assert_empty pushes(OIDC.merge("SPOOL_ALLOWED_USERS" => "lee@spool.test")) { NewMessagePushJob.perform_now(message, @topic) }

    job = JSON.parse(JSON.generate(NewMessagePushJob.new(message, @topic).serialize))
    @topic.destroy!
    assert_empty pushes { ActiveJob::Base.execute(job) }
  end

  # --- when ntfy fails -----------------------------------------------------

  test "an outage is retried for about an hour, then reported once" do
    ingest(:new_ticket)
    waited = 0

    with_sentry_configured do
      answering("503") do
        attempts = 0
        while (job = enqueued_jobs.shift)
          attempts += 1
          waited += Time.iso8601(job["scheduled_at"]) - Time.current if job["scheduled_at"]
          ActiveJob::Base.execute(job.select { |key, _| key.is_a?(String) })
        end
        assert_equal 8, attempts
      end

      assert_equal 1, sentry_events.size
    end

    assert_operator waited, :>, 1.hour
    assert_operator waited, :<, 2.hours
  end

  test "a refusal is reported at once and not retried" do
    message = ingest(:new_ticket).message

    with_sentry_configured do
      answering("403") { assert_no_enqueued_jobs { NewMessagePushJob.perform_now(message, @topic) } }

      assert_equal "Ntfy::Rejected", sentry_events.sole.exception.values.last.type
    end
  end

  # --- over the wire -------------------------------------------------------

  # The rest fake the transport. This one queues the job the way the tuber
  # consumer gets it, and posts it to a real socket.
  test "a push reaches a server" do
    server = TCPServer.new("127.0.0.1", 0)
    received = Thread.new do
      socket = server.accept
      head = socket.gets("\r\n\r\n")
      body = socket.read(head[/content-length: (\d+)/i, 1].to_i)
      socket.write("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
      socket.close
      [head, body]
    end
    message = ingest(:new_ticket).message

    @topic.update!(url: "http://127.0.0.1:#{server.addr[1]}/topic", token: "tk_abc")

    ActiveJob::Base.execute(JSON.parse(JSON.generate(NewMessagePushJob.new(message, @topic).serialize)))

    head, body = received.value
    assert_match(/\APOST \/topic HTTP/, head)
    assert_match(/^Authorization: Bearer tk_abc\r$/i, head)
    assert_equal "New ticket ##{message.ticket_id}", body
  ensure
    server&.close
  end

  private

  def ingest(fixture, received_at: nil)
    Ingest::Inbound.ingest(file_fixture("emails/#{fixture}.eml").binread, source: "test", received_at: received_at)
  end

  def outbound_reply(ticket, message_id)
    ticket.messages.create!(direction: "outbound", message_id: message_id, body: "Have you tried water?",
      headers: "Message-ID: #{message_id}", sent_at: Time.current)
  end

  # The requests the block would have sent.
  def pushes(env = {}, &block)
    [].tap { |sent| answering("200", env, sent, &block) }
  end

  def answering(code, env = {}, sent = [])
    response = Net::HTTPResponse::CODE_TO_OBJ.fetch(code).new("1.1", code, "")
    transport = ->(_uri, request) {
      sent << request
      response
    }
    real = Ntfy.method(:new)
    client = ->(**given) { real.call(**given, transport: transport) }

    with_env({"SPOOL_HOST" => "spool.test"}.merge(env)) { stubbing(Ntfy, :new, client) { yield } }
  end

  def agent(name) = Agent.create!(oidc_sub: name, email: "#{name}@spool.test", name: name)
end
