# =============================================================================
# CLOUDTRAIL  --  the AWS control-plane audit log.
# =============================================================================
# The honeynet's own telemetry (what attackers do TO the hosts) arrives through
# the CloudWatch log groups in logs.tf. This file covers the other half: what is
# done to the ACCOUNT. Those are different attack surfaces and they need
# different sources -- an actor who steals the instance role and starts calling
# IAM leaves no trace whatsoever in a web access log.
#
# This lives in the platform layer for the same reason the log groups do: the
# audit trail must outlive any individual honeynet deployment.
#
# DELIVERY PATH
# -------------
# CloudTrail requires an S3 bucket, so one is created here regardless. The
# trail ALSO delivers to a CloudWatch log group, and that is the copy Elastic
# reads -- configure the integration's `aws.cloudtrail` data stream with the
# `aws-cloudwatch` input pointed at the group this file outputs. That reuses
# the credentials and polling the CloudWatch pipeline already has, instead of
# standing up S3 notifications and an SQS queue.
#
# The S3+SQS path is what you would run in production and is worth building
# later; it scales better and keeps a tamper-evident copy. The log group is the
# pragmatic choice for a lab that already polls CloudWatch.
#
# COST
# ----
# The first copy of management events in a region is free. The charges are
# CloudWatch Logs ingestion (~$0.50/GB) and S3 storage, both trivial at lab
# volume. Data events are NOT enabled -- they are the expensive ones.
# =============================================================================

variable "enable_cloudtrail" {
  description = <<-EOT
    Create the account audit trail. Required for any detection of AWS
    control-plane activity, including everything Stratus Red Team detonates.
    Turn it off only if a trail already exists in this account -- two trails
    recording the same events means paying twice.
  EOT
  type        = bool
  default     = true
}

variable "cloudtrail_retention_days" {
  description = "CloudWatch retention for the audit trail. Kept longer than service logs by default: control-plane history is what incident reconstruction depends on."
  type        = number
  default     = 365
}

locals {
  cloudtrail_name = "${local.name_prefix}-trail"

  # Built by hand rather than referenced from the resource, to break the
  # dependency cycle: the bucket policy must name the trail, and the trail
  # cannot be created until the bucket policy exists.
  cloudtrail_arn = join("", [
    "arn:${local.partition}:cloudtrail:${local.region}:${local.account_id}",
    ":trail/${local.cloudtrail_name}",
  ])

  cloudtrail_bucket_name = "${local.name_prefix}-cloudtrail-${local.account_id}"
  cloudtrail_log_group   = "/honeynet/${var.environment}/cloudtrail"
}

# --- S3 destination (mandatory for any trail) --------------------------------
resource "aws_s3_bucket" "cloudtrail" {
  count = var.enable_cloudtrail ? 1 : 0

  bucket        = local.cloudtrail_bucket_name
  force_destroy = true # lab: let `destroy-all` actually complete

  tags = { Purpose = "cloudtrail-delivery" }
}

resource "aws_s3_bucket_public_access_block" "cloudtrail" {
  count = var.enable_cloudtrail ? 1 : 0

  bucket                  = aws_s3_bucket.cloudtrail[0].id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "cloudtrail" {
  count = var.enable_cloudtrail ? 1 : 0

  bucket = aws_s3_bucket.cloudtrail[0].id

  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "cloudtrail" {
  count = var.enable_cloudtrail ? 1 : 0

  bucket = aws_s3_bucket.cloudtrail[0].id

  rule {
    id     = "expire-trail-objects"
    status = "Enabled"

    filter {}

    expiration {
      days = var.cloudtrail_retention_days
    }
  }
}

data "aws_iam_policy_document" "cloudtrail_bucket" {
  count = var.enable_cloudtrail ? 1 : 0

  statement {
    sid    = "AWSCloudTrailAclCheck"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    actions   = ["s3:GetBucketAcl"]
    resources = [aws_s3_bucket.cloudtrail[0].arn]

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.cloudtrail_arn]
    }
  }

  statement {
    sid    = "AWSCloudTrailWrite"
    effect = "Allow"

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }

    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.cloudtrail[0].arn}/AWSLogs/${local.account_id}/*"]

    condition {
      test     = "StringEquals"
      variable = "s3:x-amz-acl"
      values   = ["bucket-owner-full-control"]
    }

    condition {
      test     = "StringEquals"
      variable = "aws:SourceArn"
      values   = [local.cloudtrail_arn]
    }
  }
}

resource "aws_s3_bucket_policy" "cloudtrail" {
  count = var.enable_cloudtrail ? 1 : 0

  bucket = aws_s3_bucket.cloudtrail[0].id
  policy = data.aws_iam_policy_document.cloudtrail_bucket[0].json
}

# --- CloudWatch Logs destination (the copy Elastic reads) --------------------
resource "aws_cloudwatch_log_group" "cloudtrail" {
  count = var.enable_cloudtrail ? 1 : 0

  name              = local.cloudtrail_log_group
  retention_in_days = var.cloudtrail_retention_days

  tags = {
    Kind   = "cloudtrail"
    Source = "aws-control-plane"
    Stream = "cloudtrail"
  }
}

data "aws_iam_policy_document" "cloudtrail_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["cloudtrail.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "cloudtrail_to_logs" {
  count = var.enable_cloudtrail ? 1 : 0

  name               = "${local.name_prefix}-cloudtrail-to-logs"
  assume_role_policy = data.aws_iam_policy_document.cloudtrail_assume.json
}

data "aws_iam_policy_document" "cloudtrail_to_logs" {
  count = var.enable_cloudtrail ? 1 : 0

  statement {
    effect = "Allow"

    actions = [
      "logs:CreateLogStream",
      "logs:PutLogEvents",
    ]

    resources = ["${aws_cloudwatch_log_group.cloudtrail[0].arn}:*"]
  }
}

resource "aws_iam_role_policy" "cloudtrail_to_logs" {
  count = var.enable_cloudtrail ? 1 : 0

  name   = "deliver-to-cloudwatch-logs"
  role   = aws_iam_role.cloudtrail_to_logs[0].id
  policy = data.aws_iam_policy_document.cloudtrail_to_logs[0].json
}

# --- the trail itself --------------------------------------------------------
resource "aws_cloudtrail" "main" {
  count = var.enable_cloudtrail ? 1 : 0

  name           = local.cloudtrail_name
  s3_bucket_name = aws_s3_bucket.cloudtrail[0].id

  # Single region is enough for a lab in one region, and halves the noise.
  # Global service events (IAM, STS) are recorded regardless of region.
  is_multi_region_trail         = false
  include_global_service_events = true
  enable_log_file_validation    = true
  enable_logging                = true

  cloud_watch_logs_group_arn = "${aws_cloudwatch_log_group.cloudtrail[0].arn}:*"
  cloud_watch_logs_role_arn  = aws_iam_role.cloudtrail_to_logs[0].arn

  # Management events only. Data events (S3 object reads, Lambda invocations)
  # are where CloudTrail bills get frightening and are not needed for any rule
  # in detections/rules/.
  event_selector {
    read_write_type           = "All"
    include_management_events = true
  }

  depends_on = [
    aws_s3_bucket_policy.cloudtrail,
    aws_iam_role_policy.cloudtrail_to_logs,
  ]
}
