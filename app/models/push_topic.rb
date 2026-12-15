# frozen_string_literal: true

# The ntfy topic an agent's pushes go to, set by that agent in Settings. Having
# one is what turns pushes on for them. See docs/notifications.md.
#
# Both halves are encrypted. The token is a credential, and so in effect is the
# URL: anyone who knows an unprotected topic's URL can read it.
class PushTopic < ApplicationRecord
  belongs_to :agent

  encrypts :url, :token

  validates :url, presence: true
  validate :url_is_a_topic, if: -> { url.present? }
  # It goes in a header, where a line break would start another one.
  validates :token, format: {with: /\A[[:graph:]]+\z/, message: "can't contain spaces"}, allow_nil: true

  # Takes the place of one that can't be read; see .for.
  before_create { self.class.where(agent_id: agent_id).delete_all }

  class << self
    # The agent's topic, or a new one to fill in. One that can't be decrypted
    # any more counts as not set, and saving the new one replaces it.
    def for(agent)
      topic = find_by(agent: agent)
      topic&.readable? ? topic : new(agent: agent)
    end

    # The topics a message goes to. Agents who share a topic get one push in it
    # between them.
    def active
      includes(:agent).order(:id).select(&:active?).uniq(&:url)
    end
  end

  # The allowlist is checked on every push, as it is on every use of an MCP
  # token: taking someone off it stops their pushes with nothing to delete.
  def active? = readable? && agent.allowed?

  def readable?
    url
    token
    true
  rescue ActiveRecord::Encryption::Errors::Base
    false
  end

  # Saves what the settings form sent. The form never shows the saved token, so
  # a blank one means "keep it" — but only for the same server. Sending it to
  # another is how a token leaks.
  def update_from_form(url:, token:)
    url = url.to_s.strip
    kept = self.token if same_server?(url)

    update(url: url, token: token.to_s.strip.presence || kept)
  end

  # Whether the database holds a token, whatever the form has just been sent.
  def token_saved? = persisted? && token_in_database.present?

  def publish(message, **) = Ntfy.new(url: url, token: token).publish(message, **)

  private

  def same_server?(other)
    return false unless persisted?

    Ntfy.topic_uri(url).origin == Ntfy.topic_uri(other).origin
  rescue Ntfy::Rejected
    false
  end

  def url_is_a_topic
    Ntfy.topic_uri(url)
  rescue Ntfy::Rejected
    errors.add(:url, "isn't a topic's address. It should look like https://ntfy.sh/your-topic")
  end
end
