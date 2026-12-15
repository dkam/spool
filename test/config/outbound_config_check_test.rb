# frozen_string_literal: true

require "test_helper"

# Loads the real initializer. Once the app has booted, after_initialize runs its
# block straight away, so loading the file is the check running at boot.
class OutboundConfigCheckTest < ActiveSupport::TestCase
  SETTINGS = %w[SPOOL_MAILBOX SMTP_ADDRESS MAILGUN_API_KEY MAILGUN_DOMAIN
    SMTP_OPENSSL_VERIFY_MODE SECRET_KEY_BASE_DUMMY].freeze

  test "production with no transport says so, and which settings it found" do
    logged = boot("production", "SPOOL_MAILBOX" => "support@example.com")

    assert_includes logged, "No transport is configured"
    assert_includes logged, "set: SPOOL_MAILBOX; not set: SMTP_ADDRESS, MAILGUN_API_KEY, MAILGUN_DOMAIN"
    assert_not_includes logged, "support@example.com"
  end

  test "production with a transport says nothing" do
    assert_empty boot("production", "SPOOL_MAILBOX" => "support@example.com", "SMTP_ADDRESS" => "smtp.example.com")
  end

  test "development with no transport says nothing" do
    assert_empty boot("development")
  end

  test "an image build says nothing" do
    assert_empty boot("production", "SECRET_KEY_BASE_DUMMY" => "1")
  end

  test "SMTP without certificate verification still warns" do
    logged = boot("production", "SPOOL_MAILBOX" => "support@example.com",
      "SMTP_ADDRESS" => "smtp.example.com", "SMTP_OPENSSL_VERIFY_MODE" => "none")

    assert_includes logged, "certificate verification is disabled"
    assert_not_includes logged, "No transport is configured"
  end

  private

  def boot(env, settings = {})
    previous = SETTINGS.index_with { |name| ENV[name] }
    original_env, original_logger = Rails.env, Rails.logger
    io = StringIO.new

    SETTINGS.each { |name| ENV[name] = settings[name] }
    Rails.env = env
    Rails.logger = ActiveSupport::Logger.new(io)
    load Rails.root.join("config/initializers/outbound_config_check.rb").to_s
    io.string
  ensure
    Rails.env = original_env
    Rails.logger = original_logger
    previous.each { |name, value| ENV[name] = value }
  end
end
