# frozen_string_literal: true

module SpoolMcp
  class MailStatus < MCP::Tool
    tool_name "mail_status"
    description "Whether mail is moving, and if not, why. Same problems the header shows, with the detail " \
      "to chase them: when the mailbox was last polled cleanly and how far it has read, the last message " \
      "ingested, live queue depths (longest_ready_seconds is how long a job has waited for a worker: if it " \
      "keeps growing, nothing is draining that tube), mail that reached Spool but was turned away or given up on, " \
      "replies not yet delivered (queue_state \"not queued\" means nothing will send it until " \
      "`bin/rails outbound:backfill` is run; ready, reserved or delayed means it's still being tried), " \
      "and replies that never will be (refused or bounced by the recipient's mail server, or given up on). Start here for \"why isn't this email in Spool?\"."
    annotations(read_only_hint: true, destructive_hint: false, open_world_hint: false)
    input_schema(properties: {})

    RECENT = 20

    class << self
      def call(server_context: nil)
        health = MailHealth.new
        reachable = Ingest::Tuber.reachable?

        SpoolMcp.ok(
          ok: health.ok?,
          problems: health.problems.map(&:to_h),
          polling: polling(health),
          last_ingested: last_ingested,
          # Live, unlike the header: this is asked for, not rendered on every page.
          queues: reachable ? Ingest::Tuber.queue_depths : "unreachable",
          # Mail that arrived and was given up on. Still in the mailbox:
          # `bin/rails jmap:rewind` (to the earliest received_at) reads it again.
          failed: health.failed.latest_first.map { |d| dropped(d) },
          # Turned away on purpose — auto-replies, bounces, bulk and list mail.
          rejected: DroppedMail.rejected.latest_first.limit(RECENT).map { |d| dropped(d) },
          # Every undelivered reply, however old; the header only counts the last week's.
          undelivered: undelivered(health.undelivered(within: 100.years), reachable:),
          # Replies that will never arrive — refused or bounced by the
          # recipient's server, or given up on — newest first. Not a fault in Spool, so not in the
          # header: each one's ticket is tagged and back in the inbox.
          undeliverable: Message.undeliverable.order(delivery_failed_at: :desc).limit(RECENT).map { |m| undeliverable(m) }
        )
      end

      private

      def polling(health)
        key = Jmap::Poller.cursor_key
        cursor = Jmap::Poller::Cursor.parse(IngestCursor.position_for(key))

        {
          configured: Jmap::Poller.configured?,
          source: key,
          last_clean_poll_at: iso(health.polled_at),
          # The receivedAt of the newest message read — where the next poll starts.
          read_up_to: cursor&.at
        }
      end

      def last_ingested
        message = Message.inbound.order(:created_at).last
        return unless message

        {at: iso(message.created_at), ticket_id: message.ticket_id, from: message.from_email, subject: message.subject}
      end

      def dropped(record)
        {
          reason: record.reason,
          from: record.from_email,
          subject: record.subject,
          message_id: record.message_id,
          received_at: iso(record.received_at),
          dropped_at: iso(record.updated_at)
        }.compact
      end

      def undelivered(messages, reachable:)
        queue_states = reachable ? Outbound::Delivery.queue_states(messages) : {}

        messages.map do |message|
          {message_id: message.id, ticket_id: message.ticket_id, composed_at: iso(message.sent_at),
           queue_state: queue_states[message.id], last_error: message.delivery_error}.compact
        end
      end

      def undeliverable(message)
        {message_id: message.id, ticket_id: message.ticket_id, composed_at: iso(message.sent_at),
         failed_at: iso(message.delivery_failed_at), error: message.delivery_error}.compact
      end

      def iso(time) = time&.utc&.iso8601
    end
  end
end
