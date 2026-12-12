# frozen_string_literal: true

require "json"
require_relative "lib/alb_log_exporter"
require_relative "lib/posthog_log_sender"

# LambdaHandler passes data from the S3 Event to the log exporter. The Lambda
# sends to PostHog only when ops-five sets POSTHOG_ROUTES, so an image built
# from this code still works with a stack that does not set it yet.
class LambdaHandler
  posthog_routes = ENV.fetch("POSTHOG_ROUTES", "")
  posthog_sender = unless posthog_routes.empty?
                     PosthogLogSender.new(routes: JSON.parse(posthog_routes))
                   end
  @exporter = AlbLogExporter.new(
    loggly_token: ENV.fetch("LOGGLY_TOKEN"),
    posthog_sender:
  )

  def self.call(event:, **_options)
    @exporter.process_event(event:)
  end
end
