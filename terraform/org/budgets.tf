# =============================================================================
# BILLING ALERTS + AUTOMATIC COST FREEZE
# =============================================================================
# Three independent layers, deliberately overlapping:
#
#   1. Budget notifications  -> email at 50% / 80% actual, 100% forecasted
#   2. CloudWatch alarm      -> a second signal on a different mechanism, in
#                               case the budget itself is misconfigured
#   3. Budget ACTION         -> at the freeze threshold, AWS attaches the
#                               cost-freeze SCP with no human in the loop
#
# (1) and (2) tell you. Only (3) actually stops anything, which is why it
# exists: the nightly teardown is a GitHub-scheduled workflow, and GitHub
# disables scheduled workflows after 60 days of repository inactivity. That is
# exactly how this lab lost its teardown between 2026-10-16 and 2026-12-19.
# Alerts that depend on someone reading email are not a guardrail.
# =============================================================================

# -----------------------------------------------------------------------------
# Notification channel for the CloudWatch billing alarm
# -----------------------------------------------------------------------------
resource "aws_sns_topic" "billing" {
  name = "${var.project}-billing-alerts"
}

data "aws_iam_policy_document" "billing_topic" {
  statement {
    sid       = "AllowCloudWatchBillingAlarms"
    effect    = "Allow"
    actions   = ["SNS:Publish"]
    resources = [aws_sns_topic.billing.arn]

    principals {
      type        = "Service"
      identifiers = ["cloudwatch.amazonaws.com"]
    }
  }
}

resource "aws_sns_topic_policy" "billing" {
  arn    = aws_sns_topic.billing.arn
  policy = data.aws_iam_policy_document.billing_topic.json
}

# NOTE: AWS emails a confirmation link here. Until you click it the subscription
# sits in PendingConfirmation and the alarm delivers nothing. Terraform cannot
# confirm it for you and will still report success -- check your inbox.
resource "aws_sns_topic_subscription" "billing_email" {
  topic_arn = aws_sns_topic.billing.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

# -----------------------------------------------------------------------------
# The budget, scoped to the honeynet account only
# -----------------------------------------------------------------------------
# Lives in the management account because consolidated billing puts all spend
# here, but filtered to the member account so other projects in this
# organization do not trip the honeynet's freeze.
resource "aws_budgets_budget" "honeynet" {
  name         = "${var.project}-monthly"
  budget_type  = "COST"
  limit_amount = tostring(var.monthly_budget_usd)
  limit_unit   = "USD"
  time_unit    = "MONTHLY"

  cost_filter {
    name   = "LinkedAccount"
    values = [aws_organizations_account.honeynet.id]
  }

  # Early warning: half the budget, actual spend.
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 50
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }

  # Something is wrong: four fifths gone.
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 80
    threshold_type             = "PERCENTAGE"
    notification_type          = "ACTUAL"
    subscriber_email_addresses = [var.alert_email]
  }

  # Trajectory warning -- fires before the money is spent, which is the only
  # alert that gives you time to act.
  notification {
    comparison_operator        = "GREATER_THAN"
    threshold                  = 100
    threshold_type             = "PERCENTAGE"
    notification_type          = "FORECASTED"
    subscriber_email_addresses = [var.alert_email]
  }
}

# -----------------------------------------------------------------------------
# Second signal: CloudWatch billing alarm
# -----------------------------------------------------------------------------
# EstimatedCharges is only published in us-east-1 and only updates every few
# hours, so this is a backstop rather than a fast trip-wire. It covers the whole
# consolidated bill, not just the honeynet account -- deliberately broader than
# the budget above.
resource "aws_cloudwatch_metric_alarm" "estimated_charges" {
  alarm_name          = "${var.project}-estimated-charges"
  comparison_operator = "GreaterThanThreshold"
  evaluation_periods  = 1
  metric_name         = "EstimatedCharges"
  namespace           = "AWS/Billing"
  period              = 21600 # 6h; the metric does not update faster
  statistic           = "Maximum"
  threshold           = var.monthly_budget_usd
  alarm_description   = "Consolidated estimated charges exceeded $${var.monthly_budget_usd}."
  treat_missing_data  = "notBreaching"

  dimensions = {
    Currency = "USD"
  }

  alarm_actions = [aws_sns_topic.billing.arn]
}

# -----------------------------------------------------------------------------
# The hard backstop: automatic SCP attachment
# -----------------------------------------------------------------------------
data "aws_iam_policy_document" "budget_action_assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["budgets.amazonaws.com"]
    }
  }
}

data "aws_iam_policy_document" "budget_action_permissions" {
  statement {
    sid    = "AttachFreezePolicy"
    effect = "Allow"
    actions = [
      "organizations:AttachPolicy",
      "organizations:DetachPolicy",
      "organizations:ListPoliciesForTarget",
      "organizations:ListTargetsForPolicy",
      "organizations:DescribePolicy",
    ]
    # Scoped to the freeze policy and the honeynet OU: this role cannot attach
    # arbitrary policies to arbitrary targets.
    resources = [
      aws_organizations_policy.honeynet_freeze.arn,
      aws_organizations_organizational_unit.honeynet.arn,
    ]
  }
}

resource "aws_iam_role" "budget_action" {
  name               = "${var.project}-budget-action"
  description        = "Assumed by AWS Budgets to attach the cost-freeze SCP."
  assume_role_policy = data.aws_iam_policy_document.budget_action_assume.json
}

resource "aws_iam_role_policy" "budget_action" {
  name   = "${var.project}-budget-action"
  role   = aws_iam_role.budget_action.id
  policy = data.aws_iam_policy_document.budget_action_permissions.json
}

resource "aws_budgets_budget_action" "freeze" {
  budget_name        = aws_budgets_budget.honeynet.name
  action_type        = "APPLY_SCP_POLICY"
  notification_type  = "ACTUAL"
  execution_role_arn = aws_iam_role.budget_action.arn

  # AUTOMATIC: no approval step. A guardrail that waits for a human is not a
  # guardrail -- the whole failure mode here was nobody noticing for two months.
  approval_model = "AUTOMATIC"

  action_threshold {
    action_threshold_type  = "PERCENTAGE"
    action_threshold_value = var.freeze_threshold_percent
  }

  definition {
    scp_action_definition {
      policy_id  = aws_organizations_policy.honeynet_freeze.id
      target_ids = [aws_organizations_organizational_unit.honeynet.id]
    }
  }

  subscriber {
    address           = var.alert_email
    subscription_type = "EMAIL"
  }
}
