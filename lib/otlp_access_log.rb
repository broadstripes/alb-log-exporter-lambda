# frozen_string_literal: true

require "json"
require "time"

# Turns parsed access log entries into OpenTelemetry (OTLP) JSON log records,
# the format PostHog Logs accepts. ops-five's services/crm/vector-posthog.yaml
# sends the CRM's own log lines in the same format, with the same
# `service.name` and `deployment.environment.name` resource attributes, so
# PostHog's service and environment filters work across both kinds of line.
module OtlpAccessLog
  SERVICE_NAME = "alb"

  # The record's time comes from `timestamp`, and `target_group` replaces the
  # full ARN, so neither travels as an attribute.
  OMITTED_ATTRIBUTES = %w[timestamp target_group_arn].freeze

  # OpenTelemetry severity numbers. PostHog reads the level from the number.
  ERROR = [17, "ERROR"].freeze
  WARN = [13, "WARN"].freeze
  INFO = [9, "INFO"].freeze

  module_function

  def record(entry)
    severity_number, severity_text = severity(entry["elb_status_code"])
    {
      "timeUnixNano" => unix_nanos(entry["timestamp"]),
      "severityNumber" => severity_number,
      "severityText" => severity_text,
      "body" => { "stringValue" => body(entry) },
      "attributes" => attributes(entry)
    }
  end

  def export_request(environment:, records:)
    JSON.generate(
      "resourceLogs" => [
        {
          "resource" => { "attributes" => resource_attributes(environment) },
          "scopeLogs" => [{ "logRecords" => records }]
        }
      ]
    )
  end

  # The name in the middle of the ARN, such as "PhoenixWeb", or nil for the
  # load balancer's own responses, which have no target group.
  def target_group(entry)
    entry["target_group_arn"]&.[](%r{:targetgroup/([^/]+)}, 1)
  end

  # PostHog's text search reads only the body, so the body names the request
  # and its status, such as "GET https://example.com:443/path 200".
  def body(entry)
    request = entry["request_url"] || entry["request"]
    [entry["request_method"], request, entry["elb_status_code"]]
      .compact.join(" ")
  end

  def severity(status)
    return INFO unless status.is_a?(Integer)
    return ERROR if status >= 500
    return WARN if status >= 400

    INFO
  end

  def unix_nanos(timestamp)
    time = parse_time(timestamp)
    ((time.to_i * 1_000_000_000) + time.nsec).to_s
  end

  def parse_time(timestamp)
    Time.iso8601(timestamp.to_s)
  rescue ArgumentError
    Time.now
  end

  # Fields the load balancer logged as "-" carry no value, so they are left
  # out rather than sent as the string "-".
  def attributes(entry)
    attributes = entry.except(*OMITTED_ATTRIBUTES).filter_map do |key, value|
      next if value.nil? || value == "-"

      attribute(key, value)
    end
    target_group = target_group(entry)
    attributes << attribute("target_group", target_group) if target_group
    attributes
  end

  def attribute(key, value)
    typed = case value
            when Integer then { "intValue" => value }
            when Float then { "doubleValue" => value }
            else { "stringValue" => value.to_s }
            end
    { "key" => key, "value" => typed }
  end

  def resource_attributes(environment)
    attributes = [attribute("service.name", SERVICE_NAME)]
    if environment
      attributes << attribute("deployment.environment.name", environment)
    end
    attributes
  end

  # Callers use only record, export_request and target_group.
  private_class_method :body, :severity, :unix_nanos, :parse_time,
                       :attributes, :attribute, :resource_attributes
end
