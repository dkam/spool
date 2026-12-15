# frozen_string_literal: true

require "net/http"

# Publishes to one ntfy topic: a POST with the message as its body, and the
# title and link as headers. It knows nothing about tickets —
# NewMessagePushJob holds all of that. See docs/notifications.md.
#
# Anyone who knows an unprotected topic's URL can read it, so the URL is as
# good as a password. No error raised here quotes it.
class Ntfy
  # Worth another try: ntfy is down, unreachable or rate limiting.
  class Error < StandardError; end

  # Not worth one: a bad token, or a URL that isn't a topic.
  class Rejected < Error; end

  TIMEOUT = 10

  NETWORK_ERRORS = [SocketError, SystemCallError, IOError, Timeout::Error,
    OpenSSL::SSL::SSLError, Net::ProtocolError, Net::HTTPBadResponse].freeze

  # The topic's URL is the whole switch, the same way SENTRY_DSN is for error
  # reporting.
  def self.configured? = ENV["SPOOL_NTFY_URL"].present?

  def self.from_env
    new(url: ENV["SPOOL_NTFY_URL"], token: ENV["SPOOL_NTFY_TOKEN"])
  end

  # `transport` takes the URI and the request and returns a Net::HTTPResponse.
  # The tests pass their own.
  def initialize(url:, token: nil, transport: nil)
    @uri = topic_uri(url)
    @token = token
    @transport = transport || method(:perform)
  end

  def publish(message, title:, click: nil)
    request = Net::HTTP::Post.new(@uri, "Content-Type" => "text/plain; charset=utf-8", "Title" => title)
    request["Click"] = click if click
    request["Authorization"] = "Bearer #{@token}" if @token.present?
    request.body = message

    check(@transport.call(@uri, request))
  rescue *NETWORK_ERRORS => e
    raise Error, "couldn't reach ntfy: #{e.class}: #{e.message}"
  end

  private

  def topic_uri(url)
    uri = URI.parse(url.to_s.strip)
    return uri if uri.is_a?(URI::HTTP) && uri.host.present? && uri.path.length > 1

    raise Rejected, "SPOOL_NTFY_URL isn't a topic's URL, such as https://ntfy.sh/your-topic"
  rescue URI::InvalidURIError
    # `cause: nil` because the original's message quotes the URL.
    raise Rejected, "SPOOL_NTFY_URL isn't a URL", cause: nil
  end

  def check(response)
    case response
    when Net::HTTPSuccess
      nil
    when Net::HTTPTooManyRequests, Net::HTTPRequestTimeout, Net::HTTPServerError
      raise Error, "ntfy answered #{response.code}"
    else
      raise Rejected, "ntfy answered #{response.code} — check SPOOL_NTFY_URL and SPOOL_NTFY_TOKEN"
    end
  end

  def perform(uri, request)
    Net::HTTP.start(uri.hostname, uri.port, use_ssl: uri.scheme == "https",
      open_timeout: TIMEOUT, read_timeout: TIMEOUT, write_timeout: TIMEOUT) { |http| http.request(request) }
  end
end
