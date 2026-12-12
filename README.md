# alb-log-exporter-lambda
AWS ALB Log Exporter

The Lambda receives an S3 event for each access log file that a load balancer writes, parses every line, and sends the lines to Loggly and, when `POSTHOG_ROUTES` is set, to PostHog Logs. ops-five's `deploy-alb-log-exporter` command deploys it and sets both environment variables.

## Options
- Set the loggly token with the `LOGGLY_TOKEN` environment variable
- Set `POSTHOG_ROUTES` to send the lines to PostHog Logs as well. It is JSON that names the PostHog project token for each target group and the environment to label its lines with, and the token for every other line:
  ``` json
  {
    "default_token": "phc_production",
    "target_groups": {
      "PhoenixWeb": {"environment": "phoenix", "token": "phc_production"},
      "GrotonWeb": {"environment": "groton", "token": "phc_staging"}
    }
  }
  ```
  When it is unset or empty, the Lambda sends to Loggly only.

## What PostHog receives
Each line becomes one OpenTelemetry log record in the same format that ops-five's `services/crm/vector-posthog.yaml` uses for the CRM's own log lines. The record's resource attributes are `service.name`, always `alb`, and `deployment.environment.name`, the environment of the line's target group, which is left out for target groups the routes do not list. The body is the request method, URL and status code, such as `GET https://example.com:443/path 200`. The severity is ERROR for a 5xx status, WARN for a 4xx status, and INFO otherwise. Every parsed field except the timestamp becomes an attribute, and `target_group` holds the target group's name in place of its ARN. Fields the load balancer logged as `-` are left out.

The Lambda parses and sends 1,000 lines at a time, each slice to Loggly and then to PostHog, so its memory does not grow with the size of the file. When PostHog answers a batch with 429 or a 5xx, or the request times out, the Lambda sends the batch again up to twice, waiting 1 and then 2 seconds. When a line does not parse, PostHog refuses a batch with any other status, or the third attempt fails too, the Lambda raises, so the invocation fails and AWS retries it. Whatever the Lambda had sent before the failure stays in Loggly and PostHog, so the retry sends those lines to them a second time.

## Useful commands
Generating a concatenated gzip file:
``` sh
gzip -c -n file1 > file.gz
gzip -c -n file2 >> file.gz
```
