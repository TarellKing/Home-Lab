# =============================================================================
# LOG READER  --  the identity the Elastic Agent uses to pull CloudWatch logs.
# =============================================================================
# The agent runs in Docker on a WSL box outside AWS, so there is no instance
# role to attach and no OIDC path available to it. A static access key is the
# only option here; the mitigation is that the key can do almost nothing.
#
# Its entire permission set is read-only, and scoped to this lab's log groups:
# it can enumerate log groups, and read streams and events under /honeynet/*.
# It cannot write, cannot delete, cannot touch any other log group, and has no
# access to anything outside CloudWatch Logs. A leak of this key exposes
# honeypot telemetry that is already deliberately attacker-facing.
#
# DELIBERATELY NOT HERE: the access key itself. aws_iam_access_key would write
# the secret into Terraform state -- which lives in S3 and is read by CI. Mint
# it by hand and put it only in ~/.aws/credentials on the box.
#
# The agent reads it at /usr/share/elastic-agent/.aws/credentials, profile
# `default`, via a read-only bind mount of ~/.aws (see stack/docker-compose.yml).
# =============================================================================

variable "enable_log_reader_user" {
  description = <<-EOT
    Create the read-only IAM user the Elastic Agent authenticates as.
    Required for CloudWatch ingest to work at all. Turn it off only if the
    agent is given credentials some other way.
  EOT
  type        = bool
  default     = true
}

resource "aws_iam_user" "log_reader" {
  count = var.enable_log_reader_user ? 1 : 0

  name = "${local.name_prefix}-log-reader"
  path = "/"

  tags = {
    Purpose = "elastic-agent-cloudwatch-ingest"
    Access  = "read-only"
  }
}

data "aws_iam_policy_document" "log_reader" {
  count = var.enable_log_reader_user ? 1 : 0

  # DescribeLogGroups cannot be resource-scoped -- the API lists groups, so it
  # is authorised against "*". The prefix filter is applied by the agent, not
  # by IAM. This is the one statement that sees beyond /honeynet/*, and it
  # reveals only log group NAMES, never their contents.
  statement {
    sid       = "EnumerateLogGroups"
    effect    = "Allow"
    actions   = ["logs:DescribeLogGroups"]
    resources = ["*"]
  }

  # Reading actual log data is confined to this lab's namespace.
  statement {
    sid    = "ReadHoneynetLogs"
    effect = "Allow"

    actions = [
      "logs:DescribeLogStreams",
      "logs:GetLogEvents",
      "logs:FilterLogEvents",
    ]

    resources = [
      "arn:${local.partition}:logs:${local.region}:${local.account_id}:log-group:/honeynet/*:*",
    ]
  }

  # The Elastic AWS integration calls this on startup to resolve the account
  # it is pointed at. Harmless, and omitting it produces a confusing failure.
  statement {
    sid       = "WhoAmI"
    effect    = "Allow"
    actions   = ["sts:GetCallerIdentity"]
    resources = ["*"]
  }
}

resource "aws_iam_user_policy" "log_reader" {
  count = var.enable_log_reader_user ? 1 : 0

  name   = "read-honeynet-cloudwatch-logs"
  user   = aws_iam_user.log_reader[0].name
  policy = data.aws_iam_policy_document.log_reader[0].json
}

output "log_reader_user" {
  description = "IAM user the Elastic Agent authenticates as."
  value       = var.enable_log_reader_user ? aws_iam_user.log_reader[0].name : null
}
