# frozen_string_literal: true

# Tells one agent's ntfy topic that a customer has written in. A job for each
# topic, so that retrying one that failed doesn't push to the others again. See
# docs/notifications.md.
#
# The push says which ticket and nothing about who wrote or what they said:
# it passes through a server that may not be ours, and shows on a lock screen.
class NewMessagePushJob < ApplicationJob
  # Mail that reached the mailbox longer ago than this is a backlog being
  # read, such as a new SPOOL_JMAP_FOLDER from its beginning, and would be a
  # push for every message in it.
  FRESH_FOR = 24.hours

  # Eight attempts spread over a bit more than an hour. Late is fine: the
  # ticket is in the inbox either way.
  retry_on(Ntfy::Error, wait: :polynomially_longer, attempts: 8) { |_job, error| report(error) }

  # After retry_on, because the last handler declared is tried first and
  # Rejected is an Error too.
  discard_on(Ntfy::Rejected) { |_job, error| report(error) }

  # The message was deleted, or the agent turned pushes off, before it went.
  discard_on ActiveJob::DeserializationError

  class << self
    # Queue the pushes for a message Ingest::Inbound has just stored. Never
    # raises: the mail is in, and failing here would have the consumer retry
    # an ingest that worked.
    #
    # `received_at` is when the mailbox got the message, where the source
    # knows. Not the Date header, which is whatever the sender's clock said.
    def enqueue_for(message, received_at: nil)
      return if message.ticket.spam? || backlog?(received_at)

      PushTopic.active.each { |topic| perform_later(message, topic) }
    rescue => e
      Rails.logger.error "[NewMessagePushJob] enqueue failed for message #{message.id}: #{e.class}: #{e.message}"
      report(e)
      nil
    end

    def report(error)
      Sentry.capture_exception(error, tags: {service: "ntfy"})
    end

    private

    def backlog?(received_at)
      received_at.present? && received_at.to_time < FRESH_FOR.ago
    end
  end

  def perform(message, topic)
    ticket = message.ticket
    # Either can have changed since it was queued.
    return if ticket.spam? || !topic.active?

    text = first_message?(message) ? "New ticket ##{ticket.id}" : "Reply on ##{ticket.id}"
    topic.publish(text, title: "Spool", click: link_to(message))
    Rails.logger.info "[NewMessagePushJob] pushed message #{message.id} (ticket #{ticket.id}) to agent #{topic.agent_id}'s topic"
  end

  private

  def first_message?(message)
    message.ticket.messages.where(id: ...message.id).none?
  end

  # From SPOOL_HOST, not Action Mailer's default_url_options, which only
  # describe links in mail. Without a host the push goes out with no link.
  def link_to(message)
    return if ENV["SPOOL_HOST"].blank?

    Rails.application.routes.url_helpers.ticket_url(
      message.ticket,
      host: ENV["SPOOL_HOST"],
      protocol: Rails.application.config.force_ssl ? "https" : "http",
      anchor: "message-#{message.id}"
    )
  end
end
