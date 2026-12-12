# frozen_string_literal: true

require_relative "../lib/alb_log_exporter"
require_relative "../lib/posthog_log_sender"

RSpec.describe AlbLogExporter do
  subject(:exporter) { described_class.new(loggly_token: "faketoken") }

  let(:logger_class) { class_double(Logger) }
  let(:logger) { instance_double(Logger, debug: nil, info: nil, error: nil) }
  let(:s3_client_class) { class_double(Aws::S3::Client) }
  let(:s3_client) { instance_double(Aws::S3::Client) }

  before do
    s3_client_class.as_stubbed_const
    allow(s3_client_class).to receive(:new).and_return(s3_client)
  end

  def stub_logger
    logger_class.as_stubbed_const
    allow(logger_class).to receive(:new).and_return(logger)
  end

  def stub_s3_get_object(bucket:, key:, io:)
    allow(s3_client).to receive(:get_object)
      .with(bucket:, key:)
      .and_return(
        instance_double(
          Aws::S3::Types::GetObjectOutput,
          body: io
        )
      )
  end

  describe "#process_event" do
    it "fails if the event has no records" do
      stub_logger
      event = {}

      expect { exporter.process_event(event:) }.to raise_error(/No records/)
    end

    it "processes an uncompressed log file" do
      stub_logger
      event = {
        "Records" => [
          {
            "s3" => {
              "bucket" => { "name" => "dummybucket" },
              "object" => { "key" => "filekey.log" }
            }
          }
        ]
      }
      stub_s3_get_object(
        bucket: "dummybucket",
        key: "filekey.log",
        io: File.open("#{__dir__}/support/example.log")
      )
      stub_request(:post, /logs-01\.loggly\.com/)

      exporter.process_event(event: event)

      expect(logger).not_to have_received(:error)
      example_output = File.read("#{__dir__}/support/example.ndjson")
      expect(WebMock)
        .to have_requested(
          :post,
          "https://logs-01.loggly.com/bulk/faketoken/tag/access_logs/"
        )
        .once
        .with(body: example_output)
    end

    it "processes a single compressed log file" do
      stub_logger
      event = {
        "Records" => [
          {
            "s3" => {
              "bucket" => { "name" => "dummybucket" },
              "object" => { "key" => "filekey.log.gz" }
            }
          }
        ]
      }
      stub_s3_get_object(
        bucket: "dummybucket",
        key: "filekey.log.gz",
        io: File.open("#{__dir__}/support/example.log.gz")
      )
      stub_request(:post, /logs-01\.loggly\.com/)
      exporter.process_event(event: event)
      expect(logger).not_to have_received(:error)
      example_output = File.read("#{__dir__}/support/example.ndjson")
      expect(WebMock)
        .to have_requested(
          :post,
          "https://logs-01.loggly.com/bulk/faketoken/tag/access_logs/"
        )
        .once
        .with(body: example_output)
    end

    context "with a PostHog sender" do
      subject(:exporter) do
        described_class.new(loggly_token: "faketoken", posthog_sender:)
      end

      let(:posthog_sender) { instance_double(PosthogLogSender) }

      def event
        {
          "Records" => [
            {
              "s3" => {
                "bucket" => { "name" => "dummybucket" },
                "object" => { "key" => "filekey.log" }
              }
            }
          ]
        }
      end

      before do
        stub_logger
        stub_s3_get_object(
          bucket: "dummybucket",
          key: "filekey.log",
          io: File.open("#{__dir__}/support/example.log")
        )
        stub_request(:post, /logs-01\.loggly\.com/)
      end

      it "sends the same parsed entries to PostHog as to Loggly" do
        allow(posthog_sender).to receive(:send_entries)

        exporter.process_event(event:)

        expected = File.readlines("#{__dir__}/support/example.ndjson")
                       .map { JSON.parse(_1) }
        expect(posthog_sender).to have_received(:send_entries).with(expected)
        expect(WebMock).to have_requested(:post, /loggly/).once
      end

      it "sends each slice to Loggly and then to PostHog" do
        stub_const("AlbLogExporter::SLICE_SIZE", 2)
        calls = []
        stub_request(:post, /logs-01\.loggly\.com/).to_return do
          calls << :loggly
          { status: 200 }
        end
        allow(posthog_sender).to receive(:send_entries) do |entries|
          calls << [:posthog, entries.size]
        end

        exporter.process_event(event:)

        expect(calls).to eq(
          [:loggly, [:posthog, 2], :loggly, [:posthog, 2],
           :loggly, [:posthog, 1]]
        )
      end

      it "sends the slices before a line that does not parse" do
        stub_const("AlbLogExporter::SLICE_SIZE", 2)
        lines = File.readlines("#{__dir__}/support/example.log")
        stub_s3_get_object(
          bucket: "dummybucket", key: "filekey.log",
          io: StringIO.new([*lines[0, 2], "not a log line\n", *lines[2..]].join)
        )
        allow(posthog_sender).to receive(:send_entries)

        expect { exporter.process_event(event:) }
          .to raise_error(/failed to process all files/)
        expect(WebMock).to have_requested(:post, /loggly/).once
        expect(posthog_sender).to have_received(:send_entries).once
      end

      it "fails the event when PostHog refuses a batch" do
        allow(posthog_sender).to receive(:send_entries)
          .and_raise(PosthogLogSender::RequestFailed, "refused")

        expect { exporter.process_event(event:) }
          .to raise_error(/failed to process all files/)
        expect(logger).to have_received(:error).with(/refused/)
      end
    end

    it "extracts multiple log files from the event"
    it "handles errors"
  end
end
