# frozen_string_literal: true

require "logger"
require "net/http"
require "zlib"
require_relative "otlp_access_log"

# Sends parsed access log entries to PostHog Logs, each to the PostHog project
# for its target group. `routes` is the parsed POSTHOG_ROUTES environment
# variable, which ops-five's deploy-alb-log-exporter command sets:
#
#   {
#     "default_token" => "phc_...",
#     "target_groups" => {
#       "PhoenixWeb" => { "environment" => "phoenix", "token" => "phc_..." }
#     }
#   }
#
# An entry whose target group is not listed, such as the link shortener's or
# one of the load balancer's own redirects, goes to the default project, which
# is the production environment's, with no environment attribute.
class PosthogLogSender
  # Raised when PostHog refuses a batch, so the Lambda fails and its Failing
  # alarm fires instead of losing the lines without a trace.
  class RequestFailed < StandardError; end

  ENDPOINT = URI("https://us.i.posthog.com/i/v1/logs")

  # PostHog rejects a request body over 2 MiB once decompressed, so each batch
  # stays under this many bytes of uncompressed JSON, as the Vector sink does.
  MAX_BATCH_BYTES = 1_000_000

  # The seconds the sender waits before each retry of a batch, so it makes
  # three attempts in all before it raises.
  RETRY_DELAYS = [1, 2].freeze
  TRANSIENT_ERRORS = [
    Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNRESET, EOFError
  ].freeze

  # `sleeper` waits the given number of seconds between retries; specs pass
  # one that only records the delays.
  def initialize(routes:, logger: Logger.new($stdout),
                 sleeper: Kernel.method(:sleep))
    validate!(routes)
    @default_token = routes["default_token"]
    @target_groups = routes.fetch("target_groups", {})
    @logger = logger
    @sleeper = sleeper
  end

  def send_entries(entries)
    return if entries.empty?

    with_connection do |http|
      entries.group_by { route(_1) }.each do |(token, environment), group|
        batches(group.map { OtlpAccessLog.record(_1) }).each do |records|
          body = OtlpAccessLog.export_request(environment:, records:)
          post(http:, token:, body:)
        end
      end
    end
  end

  private

  # Raises when the routes are not an object or any route has no token, so a
  # bad POSTHOG_ROUTES fails the Lambda as it starts, before it sends anything,
  # rather than after Loggly has received part of a file.
  def validate!(routes)
    missing = missing_tokens(routes)
    return if missing.empty?

    raise ArgumentError, "POSTHOG_ROUTES has no token for #{missing.join(', ')}"
  end

  # The names of the routes whose token is missing or empty.
  def missing_tokens(routes)
    target_groups = routes.is_a?(Hash) && routes.fetch("target_groups", {})
    unless target_groups.is_a?(Hash)
      raise ArgumentError, "POSTHOG_ROUTES is not a routes object"
    end

    target_groups.transform_values { _1["token"] if _1.is_a?(Hash) }
                 .merge("default_token" => routes["default_token"])
                 .reject { |_, token| token.is_a?(String) && !token.empty? }
                 .keys
  end

  def route(entry)
    route = @target_groups[OtlpAccessLog.target_group(entry)]
    return [@default_token, nil] unless route

    [route["token"], route["environment"]]
  end

  # Splits records into batches whose JSON stays under MAX_BATCH_BYTES, with
  # room left for the export request around them.
  def batches(records)
    size = 0
    records.slice_before do |record|
      record_size = JSON.generate(record).bytesize + 1
      size += record_size
      next false unless size > MAX_BATCH_BYTES - 1_000

      size = record_size
      true
    end.to_a
  end

  def with_connection(&)
    Net::HTTP.start(
      ENDPOINT.host, ENDPOINT.port,
      use_ssl: true, open_timeout: 10, read_timeout: 20, &
    )
  end

  def post(http:, token:, body:)
    response = with_retries { http.request(request(token:, body:)) }
    unless response.is_a?(Net::HTTPSuccess)
      raise RequestFailed,
            "PostHog refused a batch: #{response.code} #{response.body}"
    end

    @logger.info("sent #{body.bytesize} bytes to posthog")
  end

  # Sends a request again when it timed out, lost its connection, or PostHog
  # answered 429 or a 5xx, waiting RETRY_DELAYS seconds between attempts, and
  # returns the last response. A short PostHog problem then costs a few seconds
  # instead of failing the file, which would make AWS send the whole file to
  # Loggly and PostHog again.
  def with_retries
    RETRY_DELAYS.each do |delay|
      response = yield
      return response unless retryable?(response)

      @logger.warn("PostHog answered #{response.code}, retrying in #{delay}s")
      @sleeper.call(delay)
    rescue *TRANSIENT_ERRORS => e
      @logger.warn("#{e.class} from PostHog, retrying in #{delay}s")
      @sleeper.call(delay)
    end
    yield
  end

  def retryable?(response)
    response.is_a?(Net::HTTPTooManyRequests) ||
      response.is_a?(Net::HTTPServerError)
  end

  def request(token:, body:)
    request = Net::HTTP::Post.new(ENDPOINT)
    request["Authorization"] = "Bearer #{token}"
    request["Content-Type"] = "application/json"
    request["Content-Encoding"] = "gzip"
    request.body = Zlib.gzip(body)
    request
  end
end
