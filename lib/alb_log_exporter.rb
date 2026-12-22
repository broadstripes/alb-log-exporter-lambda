# frozen_string_literal: true

require "logger"
require "json"
require "zlib"
require "aws-sdk-s3"
require_relative "alb_log_parser"

# Downloads log files from S3, parses them and sends them to PostHog Logs
# through a PosthogLogSender
class AlbLogExporter
  # The exporter parses and sends this many lines at a time, so its memory does
  # not grow with the size of the file.
  SLICE_SIZE = 1000

  def initialize(posthog_sender:)
    @logger = Logger.new($stdout)
    @posthog_sender = posthog_sender
    @s3 = Aws::S3::Client.new
    @parser = AlbLogParser.new
  end

  # Each slice of a file goes to PostHog before the next slice is parsed. When a
  # line does not parse or PostHog refuses a batch, the file fails, but whatever
  # the Lambda had already sent stays in PostHog, so the Lambda's retry sends
  # those lines a second time.
  def process_event(event:)
    check_event!(event)

    success = true
    s3_objects(event["Records"]).each do |bucket, key|
      process_file(bucket:, key:)
    rescue StandardError => e
      @logger.error(e.full_message)
      success = false
    end
    raise StandardError, "failed to process all files" unless success
  end

  def check_event!(event)
    @logger.info("event = #{JSON.dump(event)}")
    raise ArgumentError, "No records!" unless event.key?("Records")
  end

  def s3_objects(records)
    objects = records.map do |record|
      bucket = get_record_bucket(record)
      key = get_record_key(record)
      next unless bucket && key

      @logger.info("got object: s3://#{bucket}/#{key}")
      [bucket, key]
    end

    @logger.info("got #{objects.length} files")

    objects
  end

  def get_record_bucket(record)
    bucket = record.dig("s3", "bucket", "name")
    if bucket.nil? || bucket.empty?
      @logger.error("bad bucket (#{record.inspect})")
      nil
    else
      bucket
    end
  end

  def get_record_key(record)
    key = record.dig("s3", "object", "key")
    if key.nil? || key.empty?
      @logger.error("bad key (#{record.inspect})")
      nil
    else
      key
    end
  end

  def fetch_log_file(bucket:, key:)
    @logger.info("fetching file (#{bucket}, #{key})")
    s3_resp = @s3.get_object(bucket: bucket, key: key)
    if key.end_with?(".gz")
      Zlib::GzipReader.zcat(s3_resp.body)
    else
      s3_resp.body.read
    end
  end

  def process_file(bucket:, key:)
    file = fetch_log_file(bucket:, key:)
    file.each_line.each_slice(SLICE_SIZE) do |lines|
      @posthog_sender.send_entries(lines.map { @parser.parse_line(_1) })
    end
  end
end
