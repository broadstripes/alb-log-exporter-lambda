# frozen_string_literal: true

require "zlib"
require_relative "../lib/posthog_log_sender"

RSpec.describe PosthogLogSender do
  subject(:sender) do
    described_class.new(routes:, logger:, sleeper: ->(secs) { delays << secs })
  end

  let(:logger) { instance_double(Logger, info: nil, warn: nil) }
  let(:endpoint) { "https://us.i.posthog.com/i/v1/logs" }
  let(:requests) { [] }
  let(:delays) { [] }
  let(:routes) do
    {
      "default_token" => "phc_production",
      "target_groups" => {
        "PhoenixWeb" => {
          "environment" => "phoenix", "token" => "phc_production"
        },
        "GrotonWeb" => { "environment" => "groton", "token" => "phc_staging" }
      }
    }
  end

  before do
    stub_request(:post, endpoint).to_return do |request|
      requests << request
      { status: 200 }
    end
  end

  def entry(target_group)
    arn = "arn:aws:elasticloadbalancing:us-east-1:123456789000:" \
          "targetgroup/#{target_group}/abc123"
    {
      "timestamp" => "2026-12-10T01:30:00.000000Z",
      "elb_status_code" => 200,
      "request_method" => "GET",
      "request_url" => "https://example.com:443/",
      "target_group_arn" => target_group ? arn : "-"
    }
  end

  # What each request carried: its token, its environment and its line count.
  def sent
    requests.map do |request|
      resource_logs = JSON.parse(Zlib.gunzip(request.body))["resourceLogs"][0]
      {
        token: request.headers["Authorization"],
        environment: environment(resource_logs),
        lines: resource_logs.dig("scopeLogs", 0, "logRecords").size
      }
    end
  end

  def environment(resource_logs)
    resource_logs.dig("resource", "attributes")
                 .find { _1["key"] == "deployment.environment.name" }
                 &.dig("value", "stringValue")
  end

  it "sends each entry to the project and environment of its target group" do
    sender.send_entries(
      [entry("PhoenixWeb"), entry("GrotonWeb"), entry("PhoenixWeb")]
    )

    expect(sent).to contain_exactly(
      { token: "Bearer phc_production", environment: "phoenix", lines: 2 },
      { token: "Bearer phc_staging", environment: "groton", lines: 1 }
    )
  end

  it "sends other target groups, and none, to the default project" do
    sender.send_entries([entry("LinkShortener"), entry(nil)])

    expect(sent).to eq(
      [{ token: "Bearer phc_production", environment: nil, lines: 2 }]
    )
  end

  it "gzips the request body and labels it as JSON" do
    sender.send_entries([entry("PhoenixWeb")])

    expect(WebMock).to have_requested(:post, endpoint).with(
      headers: { "Content-Encoding" => "gzip",
                 "Content-Type" => "application/json" }
    )
  end

  it "splits the entries into batches under the size limit" do
    stub_const("PosthogLogSender::MAX_BATCH_BYTES", 2_500)

    sender.send_entries(Array.new(10) { entry("PhoenixWeb") })

    expect(requests.size).to be > 1
    expect(sent.sum { _1[:lines] }).to eq(10)
    expect(requests.map { Zlib.gunzip(_1.body).bytesize }).to all(be < 2_500)
  end

  it "raises at once when PostHog refuses a batch" do
    stub_request(:post, endpoint).to_return(status: 400, body: "bad request")

    expect { sender.send_entries([entry("PhoenixWeb")]) }.to raise_error(
      PosthogLogSender::RequestFailed, /400 bad request/
    )
    expect(WebMock).to have_requested(:post, endpoint).once
  end

  it "retries a rate limit, a server error and a timeout" do
    stub_request(:post, endpoint)
      .to_return(status: 429).then.to_timeout.then.to_return(status: 200)

    sender.send_entries([entry("PhoenixWeb")])

    expect(WebMock).to have_requested(:post, endpoint).times(3)
    expect(delays).to eq([1, 2])
  end

  it "raises when the batch still fails after two retries" do
    stub_request(:post, endpoint).to_return(status: 503, body: "busy")

    expect { sender.send_entries([entry("PhoenixWeb")]) }.to raise_error(
      PosthogLogSender::RequestFailed, /503 busy/
    )
    expect(WebMock).to have_requested(:post, endpoint).times(3)
  end

  it "raises the last timeout when every attempt times out" do
    stub_request(:post, endpoint).to_timeout

    expect { sender.send_entries([entry("PhoenixWeb")]) }
      .to raise_error(Net::OpenTimeout)
    expect(WebMock).to have_requested(:post, endpoint).times(3)
  end

  it "refuses routes that are not an object or lack a token" do
    no_route_token = routes.merge(
      "target_groups" => { "GrotonWeb" => { "environment" => "groton" } }
    )

    expect { described_class.new(routes: nil) }
      .to raise_error(ArgumentError, /not a routes object/)
    expect { described_class.new(routes: routes.except("default_token")) }
      .to raise_error(ArgumentError, /no token for default_token/)
    expect { described_class.new(routes: no_route_token) }
      .to raise_error(ArgumentError, /no token for GrotonWeb/)
  end

  it "sends nothing when there are no entries" do
    sender.send_entries([])

    expect(WebMock).not_to have_requested(:post, endpoint)
  end
end
