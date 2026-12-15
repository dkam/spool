# frozen_string_literal: true

# Say out loud, once at boot, the two outbound mail settings that are otherwise
# silent. Both are warnings rather than fatal, because both can be meant; the
# log line puts them where the operator is already looking.
#
# after_initialize because Outbound::Delivery is autoloaded.
Rails.application.config.after_initialize do
  # An image build has no runtime configuration. See auth_config_check.rb.
  next if ENV["SECRET_KEY_BASE_DUMMY"].present?

  # No transport. Replies are stored and nothing is emailed, which is right for
  # an install not sending mail yet and a surprise in any other. Production
  # only: a development checkout is meant to be like this.
  if Rails.env.production? && !Outbound::Delivery.configured?
    Rails.logger.warn(
      "[outbound] No transport is configured, so replies are stored and not emailed " \
      "(#{Outbound::Delivery.settings_found}). Set SMTP_ADDRESS + SPOOL_MAILBOX for SMTP, or " \
      "MAILGUN_API_KEY + MAILGUN_DOMAIN + SPOOL_MAILBOX for Mailgun, then run bin/rails outbound:backfill."
    )
  end

  # TLS certificate verification disabled — the one SMTP setting that's a real
  # footgun on customer-facing correspondence. A MITM on the SMTP hop to the
  # relay could read or tamper with replies going to real customers, and
  # nothing else in the app surfaces that the connection is unverified: the
  # sends succeed, delivered_at gets stamped, and the thread shows "sent".
  #
  # SMTP_OPENSSL_VERIFY_MODE=none is the documented escape hatch for a local
  # relay with a self-signed cert, and that's a legitimate setup — just not one
  # that should drift into a production deploy unnoticed.
  if Outbound::Smtp.configured? && ENV["SMTP_OPENSSL_VERIFY_MODE"].to_s.downcase == "none"
    Rails.logger.warn(
      "[outbound] SMTP_OPENSSL_VERIFY_MODE=none — SMTP certificate verification is " \
      "disabled. Outbound replies to customers are vulnerable to interception on the " \
      "SMTP hop. Only safe against a trusted local relay; remove for any public SMTP server."
    )
  end
end
