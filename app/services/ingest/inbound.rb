# frozen_string_literal: true

module Ingest
  # Turns raw RFC822 into a ticket and a message. The single entry point for
  # inbound mail, whatever delivered it.
  #
  # Keeping this boundary clean is the point: the IMAP poller's only job is to
  # hand raw bytes to `ingest`. Swapping it for a provider webhook later means
  # writing a controller that calls the same method — a config change, not a
  # refactor. The test suite drives it straight from fixture .eml files with no
  # mailbox and no queue in the loop. See docs/ingest.md.
  #
  # Idempotent. Both retry paths — an IMAP re-poll, a provider redelivery — can
  # deliver the same message twice, and the unique index on messages.message_id
  # is what makes the second one a no-op.
  module Inbound
    Result = Struct.new(:outcome, :message, :ticket, :reason, keyword_init: true) do
      def created? = outcome == :created
      def duplicate? = outcome == :duplicate
      def rejected? = outcome == :rejected
    end

    module_function

    # `received_at` is when the mailbox says the message arrived (JMAP's
    # receivedAt), where the source knows it. Only a dropped message keeps it:
    # it is where the poller has to be rewound to read that message again.
    def ingest(raw, source: nil, received_at: nil)
      mail = ::Mail.read_from_string(raw)

      if (reason = LoopGuard.reject_reason(mail))
        # A bounce is never a ticket, but one about a reply of ours is news
        # for that reply's ticket. See Bounce.
        if (bounced = Bounce.record!(mail))
          reason = "bounce for reply #{bounced.id} on ticket ##{bounced.ticket_id}"
        end

        Rails.logger.info "[Ingest] rejected (#{reason})"
        DroppedMail.record!(kind: "rejected", reason: reason, raw: raw, mail: mail,
          source: source, received_at: received_at)
        return Result.new(outcome: :rejected, reason: reason)
      end

      message_id = message_id_for(mail, raw)

      # Cheap pre-check. The unique index below is the real guarantee — this
      # only avoids doing the parse-compress-write work to then throw it away.
      if (existing = ::Message.find_by(message_id: message_id))
        Rails.logger.info "[Ingest] duplicate #{message_id}"
        return Result.new(outcome: :duplicate, message: existing, ticket: existing.ticket)
      end

      result = persist(mail, raw, message_id, source)

      # After the commit, never inside it: a push for a message that was then
      # rolled back would link to a ticket that doesn't exist.
      NewMessagePushJob.enqueue_for(result.message, received_at: received_at)
      result
    rescue ActiveRecord::RecordNotUnique
      # Lost the race with a concurrent worker ingesting the same message.
      existing = ::Message.find_by(message_id: message_id)
      Result.new(outcome: :duplicate, message: existing, ticket: existing&.ticket)
    end

    def persist(mail, raw, message_id, source)
      split = MimeSplitter.new(mail).call
      from = sender(mail)
      sent_at = mail.date&.to_time || Time.current

      ApplicationRecord.transaction do
        customer = Customer.find_or_create_by_email!(from[:email], name: from[:name])
        ticket = Threader.find_ticket(mail, customer) || Ticket.create!(
          customer: customer,
          subject: clean_subject(mail),
          state: "open",
          last_activity_at: sent_at
        )

        message = ::Message.new(
          ticket: ticket,
          direction: "inbound",
          message_id: message_id,
          in_reply_to: Threader.header_ids(mail, "in-reply-to").first,
          references_header: Threader.header_ids(mail, "references").join(" ").presence,
          from_email: from[:email],
          from_name: from[:name],
          subject: mail.subject.to_s.presence,
          sent_at: sent_at,
          headers: split.headers,
          body: split.body_document,
          body_excerpt: excerpt_for(split),
          # The uncompressed size of exactly what the two blobs hold, so
          # `SELECT SUM(raw_size), SUM(LENGTH(headers_blob) + LENGTH(body_blob))`
          # measures the real compression ratio before adopting a dictionary.
          raw_size: split.headers.bytesize + split.body_document.bytesize
        )
        message.save!

        attach!(message, split.attachments)

        # A message that failed on an earlier attempt, and has now come back
        # through a rewind, is no longer missing.
        DroppedMail.clear!(message_id)

        # Inbound reopens: a customer replying to something an agent considered
        # finished is exactly the case that must not stay buried behind a
        # closed filter.
        ticket.record_inbound_activity!(sent_at)

        # A blocked sender's mail is stored like any other — dropping it here
        # would make a wrong block unrecoverable — but the ticket goes to the
        # spam view instead of the inbox. State stays open on purpose: untag
        # it and it is back in the inbox exactly as it would have arrived.
        if customer.blocked?
          ticket.tag!(Tag::SPAM)
          Rails.logger.info "[Ingest] tagged spam (blocked sender #{customer.email})"
        end

        Rails.logger.info(
          "[Ingest] #{message_id} → ticket #{ticket.id} " \
          "(#{split.attachments.size} attachment(s), source=#{source || "unknown"})"
        )

        Result.new(outcome: :created, message: message, ticket: ticket)
      end
    end

    def attach!(message, parts)
      parts.each do |part|
        attachment = Attachment.store!(part.bytes, content_type: part.content_type)

        MessageAttachment.create!(
          message: message,
          attachment: attachment,
          filename: part.filename,
          content_id: part.content_id
        )
      end
    end

    # The quote-stripped reply, which is what the ticket list and the thread
    # summary show. The full body is kept intact in body_blob — customers
    # top-post inside quoted text often enough that throwing the original away
    # would lose real content.
    def excerpt_for(split)
      source = split.text.presence || html_to_text(split.html)
      return nil if source.blank?

      visible_reply(source).strip.presence || source.strip.truncate(2000)
    rescue => e
      # A parser that chokes on an odd quoting style must not cost us the
      # message. Fall back to the leading text.
      Rails.logger.warn "[Ingest] excerpt failed (#{e.class}): falling back to truncated body"
      source.to_s.strip.truncate(2000).presence
    end

    # A line that is nothing but dashes: a divider.
    DIVIDER = /\A\s*-{3,}\s*\z/

    # EmailReplyParser.parse_reply, except that a divider doesn't start a
    # signature. The parser takes any line beginning "--" for a signature
    # delimiter and hides it and everything under it, and form mail puts what
    # the customer actually typed between two rows of dashes — Booko's issue
    # reports lost the issue itself that way. The real delimiters ("-- ", "--")
    # and Outlook's "-----Original Message-----" still end the reply.
    #
    # The parser only ever hides a run of fragments at the end, so the reply is
    # the fragments up to the first hidden one that isn't a divider.
    def visible_reply(source)
      fragments = EmailReplyParser.read(source).fragments
      shown = fragments.take_while do |fragment|
        !fragment.hidden? || (fragment.signature? && fragment.to_s.lines.first.to_s.match?(DIVIDER))
      end
      shown.join("\n").rstrip
    end

    # Deliberately crude: this exists only so an HTML-only message still has
    # something searchable and previewable in body_excerpt. The HTML itself is
    # preserved in body_blob and is what gets rendered.
    def html_to_text(html)
      return nil if html.blank?

      html
        .gsub(%r{<(script|style|title|head)[^>]*>.*?</\1>}mi, " ")
        .gsub(%r{<br\s*/?>}i, "\n")
        .gsub(%r{</p>}i, "\n\n")
        .gsub(/<[^>]+>/, " ")
        .then { |s| CGI.unescapeHTML(s) }
        .gsub(/[ \t]+/, " ")
        .gsub(/\n{3,}/, "\n\n")
        .strip
    end

    # Reply-To wins over From. A form mailer (a contact form, Booko's issue
    # reports) has to send from its own authenticated domain, so the human who
    # filled the form travels in Reply-To — and an agent's reply is going to
    # that address regardless, so the ticket should belong to it too. The full
    # From header survives in headers_blob if it's ever needed.
    def sender(mail)
      field = [:reply_to, :from].find { |f| address_of(mail, f) } || :from
      name = begin
        mail[field]&.display_names&.first
      rescue
        nil
      end

      {email: address_of(mail, field), name: name.presence}
    rescue
      {email: nil, name: nil}
    end

    def address_of(mail, field)
      mail.public_send(field)&.first.to_s.strip.downcase.presence
    rescue
      nil
    end

    # Strips the Re:/Fwd: prefixes and Spool's own [#123] tag, so a new ticket
    # gets a clean title rather than "Re: Re: Fwd: ...".
    def clean_subject(mail)
      subject = mail.subject.to_s
        .gsub(Ticket::SUBJECT_TAG, "")
        .sub(/\A(\s*(re|aw|fwd?|vs|sv|antw)\s*(\[\d+\])?\s*:\s*)+/i, "")
        .squish

      subject.presence
    end

    # Mail without a Message-ID exists, and something has to key idempotency.
    # A content hash is the only option that still dedups a redelivery of the
    # same bytes — a random id would make every retry a new ticket. The
    # `.invalid` TLD is reserved by RFC 2606 precisely so it can never collide
    # with a real id.
    def message_id_for(mail, raw)
      id = begin
        mail.message_id
      rescue
        nil
      end
      return "<#{id}>" if id.present?

      "<sha256-#{Digest::SHA256.hexdigest(raw)}@spool.invalid>"
    end

    def sender_missing?(from)
      from[:email].blank?
    end
  end
end
