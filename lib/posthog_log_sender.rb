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

  def initialize(routes:, logger: Logger.new($stdout))
    @default_token = routes.fetch("default_token")
    @target_groups = routes.fetch("target_groups", {})
    @logger = logger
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

  def route(entry)
    route = @target_groups[OtlpAccessLog.target_group(entry)]
    return [@default_token, nil] unless route

    [route.fetch("token"), route["environment"]]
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
    response = http.request(request(token:, body:))
    unless response.is_a?(Net::HTTPSuccess)
      raise RequestFailed,
            "PostHog refused a batch: #{response.code} #{response.body}"
    end

    @logger.info("sent #{body.bytesize} bytes to posthog")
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
