# CloudWatch dashboard for the whole stack (Console → CloudWatch → Dashboards →
# inkwell). Keep it under 50 metrics: the free tier covers three dashboards of
# up to 50 each. No KMS widget (CloudWatch has no per-key usage metric) and no
# cost widget (billing metrics can't filter by tag; see cost-dashboard.sh).
locals {
  dash_region = data.aws_region.current.region

  # Dimension lists, spliced into each metric after namespace and metric name.
  dash_cf     = ["Region", "Global", "DistributionId", aws_cloudfront_distribution.web.id]
  dash_api    = ["ApiId", aws_apigatewayv2_api.http.id]
  dash_lambda = ["FunctionName", aws_lambda_function.api.function_name]
  dash_table  = ["TableName", aws_dynamodb_table.entries.name]
  dash_bucket = ["BucketName", aws_s3_bucket.web.bucket]

  dash_cognito_clients = {
    web = aws_cognito_user_pool_client.web.id
    tui = aws_cognito_user_pool_client.tui.id
  }

  # Headline numbers: one value over the dashboard's whole time range.
  dash_headlines = [
    { title = "Site requests", stat = "Sum", metric = concat(["AWS/CloudFront", "Requests"], local.dash_cf) },
    { title = "API 5xx errors", stat = "Sum", metric = concat(["AWS/ApiGateway", "5xx"], local.dash_api) },
    { title = "API latency p95", stat = "p95", metric = concat(["AWS/ApiGateway", "Latency"], local.dash_api) },
    { title = "Lambda errors", stat = "Sum", metric = concat(["AWS/Lambda", "Errors"], local.dash_lambda) },
  ]

  # Graph rows, top to bottom. Widgets in a row share the 24-column width.
  dash_rows = [
    [
      { title = "Web: requests", stat = "Sum", period = 3600, metrics = [
        concat(["AWS/CloudFront", "Requests"], local.dash_cf),
      ] },
      { title = "Web: error rate (%)", stat = "Average", period = 3600, metrics = [
        concat(["AWS/CloudFront", "4xxErrorRate"], local.dash_cf),
        concat(["AWS/CloudFront", "5xxErrorRate"], local.dash_cf),
      ] },
      { title = "Web: data out", stat = "Sum", period = 3600, metrics = [
        concat(["AWS/CloudFront", "BytesDownloaded"], local.dash_cf),
      ] },
    ],
    [
      { title = "API: requests and errors", stat = "Sum", period = 3600, metrics = [
        concat(["AWS/ApiGateway", "Count"], local.dash_api),
        concat(["AWS/ApiGateway", "4xx"], local.dash_api),
        concat(["AWS/ApiGateway", "5xx"], local.dash_api),
      ] },
      { title = "API: latency", stat = "p95", period = 3600, metrics = [
        concat(["AWS/ApiGateway", "Latency"], local.dash_api, [{ stat = "p50", label = "p50" }]),
        concat(["AWS/ApiGateway", "Latency"], local.dash_api, [{ stat = "p95", label = "p95" }]),
      ] },
    ],
    [
      { title = "Lambda: invocations and errors", stat = "Sum", period = 3600, metrics = [
        concat(["AWS/Lambda", "Invocations"], local.dash_lambda),
        concat(["AWS/Lambda", "Errors"], local.dash_lambda),
      ] },
      { title = "Lambda: duration", stat = "p95", period = 3600, metrics = [
        concat(["AWS/Lambda", "Duration"], local.dash_lambda, [{ stat = "p50", label = "p50" }]),
        concat(["AWS/Lambda", "Duration"], local.dash_lambda, [{ stat = "p95", label = "p95" }]),
      ] },
      { title = "Lambda: throttles", stat = "Sum", period = 3600, metrics = [
        concat(["AWS/Lambda", "Throttles"], local.dash_lambda),
      ] },
    ],
    [
      { title = "Data: DynamoDB capacity used", stat = "Sum", period = 3600, metrics = [
        concat(["AWS/DynamoDB", "ConsumedReadCapacityUnits"], local.dash_table, [{ label = "reads" }]),
        concat(["AWS/DynamoDB", "ConsumedWriteCapacityUnits"], local.dash_table, [{ label = "writes" }]),
      ] },
      { title = "Data: DynamoDB latency by operation", stat = "Average", period = 3600, metrics = [
        for op in ["GetItem", "PutItem", "Query", "UpdateItem", "DeleteItem"] :
        concat(["AWS/DynamoDB", "SuccessfulRequestLatency"], local.dash_table, ["Operation", op, { label = op }])
      ] },
    ],
    [
      for m in [
        { title = "Auth: sign-ins", metric = "SignInSuccesses" },
        { title = "Auth: sign-ups", metric = "SignUpSuccesses" },
        { title = "Auth: token refreshes", metric = "TokenRefreshSuccesses" },
        ] : { title = m.title, stat = "Sum", period = 3600, metrics = [
          for name, client_id in local.dash_cognito_clients :
          ["AWS/Cognito", m.metric, "UserPool", aws_cognito_user_pool.this.id, "UserPoolClient", client_id, { label = name }]
      ] }
    ],
    [
      # S3 publishes storage metrics once a day.
      { title = "Storage: web bucket size", stat = "Average", period = 86400, metrics = [
        concat(["AWS/S3", "BucketSizeBytes"], local.dash_bucket, ["StorageType", "StandardStorage"]),
      ] },
      { title = "Storage: web bucket objects", stat = "Average", period = 86400, metrics = [
        concat(["AWS/S3", "NumberOfObjects"], local.dash_bucket, ["StorageType", "AllStorageTypes"]),
      ] },
    ],
  ]
}

resource "aws_cloudwatch_dashboard" "inkwell" {
  dashboard_name = local.name

  dashboard_body = jsonencode({
    start          = "-P7D"
    periodOverride = "inherit"
    widgets = concat(
      [{
        type   = "text"
        x      = 0
        y      = 0
        width  = 24
        height = 2
        properties = {
          markdown = "**inkwell** · [${var.domain}](https://${var.domain}) · Spend is on the **inkwell** dashboard in [Billing and Cost Management](https://console.aws.amazon.com/costmanagement/home) → Dashboards."
        }
      }],
      [for i, h in local.dash_headlines : {
        type   = "metric"
        x      = i * 6
        y      = 2
        width  = 6
        height = 4
        properties = {
          title                = h.title
          view                 = "singleValue"
          region               = local.dash_region
          stat                 = h.stat
          setPeriodToTimeRange = true
          metrics              = [h.metric]
        }
      }],
      flatten([for r, row in local.dash_rows : [for c, w in row : {
        type   = "metric"
        x      = c * (24 / length(row))
        y      = 6 + r * 6
        width  = 24 / length(row)
        height = 6
        properties = {
          title   = w.title
          view    = "timeSeries"
          region  = local.dash_region
          stat    = w.stat
          period  = w.period
          metrics = w.metrics
          yAxis   = { left = { min = 0 } }
        }
      }]]),
    )
  })
}
