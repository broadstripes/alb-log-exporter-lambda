# frozen_string_literal: true

require_relative "../lib/alb_log_parser"
require_relative "../lib/otlp_access_log"

RSpec.describe OtlpAccessLog do
  let(:entry) do
    AlbLogParser.new.parse_line(
      File.readlines("#{__dir__}/support/example.log").first
    )
  end

  def attribute_map(record)
    record["attributes"].to_h { [_1["key"], _1["value"]] }
  end

  describe ".record" do
    it "names the request and its status in the body" do
      expect(described_class.record(entry)["body"]).to eq(
        "stringValue" => "GET https://example.com:443/fakepath/sub 200"
      )
    end

    it "takes its time from the timestamp, in nanoseconds" do
      seconds = Time.utc(2025, 1, 6, 23, 57, 22).to_i
      expect(described_class.record(entry)["timeUnixNano"])
        .to eq(((seconds * 1_000_000_000) + 969_776_000).to_s)
    end

    it "types each attribute and names the target group" do
      attributes = attribute_map(described_class.record(entry))

      expect(attributes).to include(
        "elb_status_code" => { "intValue" => 200 },
        "target_processing_time" => { "doubleValue" => 0.681 },
        "trace_id" => {
          "stringValue" => "Root=1-677c6de2-5d86e20c7d1a0967117a9bfb"
        },
        "target_group" => { "stringValue" => "AtlantisWeb" }
      )
      expect(attributes.keys).not_to include("timestamp", "target_group_arn")
    end

    it "leaves out the fields the load balancer logged as -" do
      entry = {
        "timestamp" => "2025-02-18T19:47:39.417332Z",
        "elb_status_code" => 500,
        "target_status_code" => "-",
        "request_method" => "GET",
        "request_url" => "https://example.com:443/",
        "target_group_arn" => "-"
      }

      expect(attribute_map(described_class.record(entry)).keys)
        .to eq(%w[elb_status_code request_method request_url])
    end

    it "maps the load balancer's status code to a severity" do
      severities = [200, 302, 404, 502, "-"].map do |status|
        described_class.record(entry.merge("elb_status_code" => status))
                       .values_at("severityNumber", "severityText")
      end

      expect(severities).to eq(
        [[9, "INFO"], [9, "INFO"], [13, "WARN"], [17, "ERROR"], [9, "INFO"]]
      )
    end
  end

  describe ".export_request" do
    let(:records) { [{ "body" => { "stringValue" => "GET / 200" } }] }

    def resource_attributes(request)
      JSON.parse(request).dig("resourceLogs", 0, "resource", "attributes")
          .to_h { [_1["key"], _1.dig("value", "stringValue")] }
    end

    it "sets the service and environment as resource attributes" do
      request = described_class.export_request(environment: "phoenix", records:)

      expect(resource_attributes(request)).to eq(
        "service.name" => "alb", "deployment.environment.name" => "phoenix"
      )
      expect(
        JSON.parse(request).dig("resourceLogs", 0, "scopeLogs", 0, "logRecords")
      ).to eq(records)
    end

    it "leaves out the environment when the line has none" do
      request = described_class.export_request(environment: nil, records:)

      expect(resource_attributes(request)).to eq("service.name" => "alb")
    end
  end
end
