# frozen_string_literal: true

namespace :ntfy do
  desc "Send a test push to SPOOL_NTFY_URL"
  task test: :environment do
    abort "SPOOL_NTFY_URL is not set, so Spool sends no pushes. See docs/notifications.md." unless Ntfy.configured?

    Ntfy.from_env.publish("Test from Spool. A new message will look like this.", title: "Spool")
    puts "Sent."
  rescue Ntfy::Error => e
    abort "Not sent: #{e.message}"
  end
end
