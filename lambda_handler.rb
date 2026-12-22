# frozen_string_literal: true

require "json"
require_relative "lib/alb_log_exporter"
require_relative "lib/posthog_log_sender"

# LambdaHandler passes data from the S3 Event to the log exporter. ops-five's
# deploy-alb-log-exporter command sets POSTHOG_ROUTES; without it the Lambda
# fails as it starts, because it would have nowhere to send the lines.
class LambdaHandler
  @exporter = AlbLogExporter.new(
    posthog_sender: PosthogLogSender.new(
      routes: JSON.parse(ENV.fetch("POSTHOG_ROUTES"))
    )
  )

  def self.call(event:, **_options)
    @exporter.process_event(event:)
  end
end
