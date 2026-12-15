# frozen_string_literal: true

# Active Record Encryption's keys, derived from secret_key_base so that there is
# no second set of keys to keep. It encrypts each agent's ntfy topic and token
# (PushTopic). Changing SECRET_KEY_BASE makes the saved ones unreadable: they
# read as not set, and the agent enters theirs again in Settings.
Rails.application.configure do
  generator = Rails.application.key_generator

  config.active_record.encryption.primary_key = generator.generate_key("spool/active record encryption primary", 32)
  config.active_record.encryption.deterministic_key = generator.generate_key("spool/active record encryption deterministic", 32)
  config.active_record.encryption.key_derivation_salt = generator.generate_key("spool/active record encryption salt", 32)
end
