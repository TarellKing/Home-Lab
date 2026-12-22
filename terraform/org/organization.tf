# =============================================================================
# ORGANIZATION GUARDRAILS
# =============================================================================
# The organization already exists (created when the account was set up), so this
# layer ADOPTS it rather than creating it. Two things are missing from it today:
#
#   1. SERVICE_CONTROL_POLICY is available org-wide but NOT enabled on the root,
#      so no SCP can be attached to anything. `enabled_policy_types` fixes that.
#   2. There are no OUs, so there is nowhere to attach a policy even once it is
#      enabled. The honeynet OU below is that anchor point.
#
# IMPORTANT: run `terraform plan` immediately after the first init and read it
# before applying. Adopting an existing organization is the one operation in
# this repo that could, if misconfigured, try to modify org-wide settings.
# A correct first plan shows ONLY "enabled_policy_types" being added.
# =============================================================================

import {
  to = aws_organizations_organization.this
  id = var.organization_id
}

resource "aws_organizations_organization" "this" {
  feature_set = "ALL"

  # Enabling SERVICE_CONTROL_POLICY on the root is the whole point of adopting
  # this resource. Without it, `aws_organizations_policy_attachment` fails.
  enabled_policy_types = ["SERVICE_CONTROL_POLICY"]

  # Currently empty in this organization; stated explicitly so the adoption is
  # a no-op rather than a silent removal.
  aws_service_access_principals = []

  lifecycle {
    # `terraform destroy` on this layer must never attempt to delete the
    # organization itself -- that would orphan every member account.
    prevent_destroy = true
  }
}

# -----------------------------------------------------------------------------
# The OU that holds disposable, deliberately vulnerable infrastructure.
# -----------------------------------------------------------------------------
resource "aws_organizations_organizational_unit" "honeynet" {
  name      = "honeynet-nonprod"
  parent_id = aws_organizations_organization.this.roots[0].id
}

# -----------------------------------------------------------------------------
# Standing guardrail -- always attached.
# -----------------------------------------------------------------------------
# Caps what the honeynet account is ABLE to spend money on, independently of
# whether anyone is watching a budget. SCPs do not apply to the management
# account, which is exactly why the honeynet is being moved out of it.
data "aws_iam_policy_document" "honeynet_guardrail" {
  # Region lock. The lab is us-east-1 only; anything launched elsewhere is
  # either a mistake or someone else using the account.
  statement {
    sid       = "RegionLock"
    effect    = "Deny"
    resources = ["*"]

    condition {
      test     = "StringNotEquals"
      variable = "aws:RequestedRegion"
      values   = [var.aws_region]
    }

    # Global endpoints are region-less and would otherwise be blocked outright.
    not_actions = [
      "iam:*", "organizations:*", "sts:*", "route53:*", "cloudfront:*",
      "support:*", "budgets:*", "ce:*", "health:*", "waf:*",
      "globalaccelerator:*", "s3:ListAllMyBuckets",
    ]
  }

  # Instance-size cap. A honeypot needs a t3.small; it never needs a GPU box,
  # which is the single most expensive way an exposed account goes wrong.
  statement {
    sid       = "SmallInstancesOnly"
    effect    = "Deny"
    actions   = ["ec2:RunInstances"]
    resources = ["arn:aws:ec2:*:*:instance/*"]

    condition {
      test     = "StringNotEquals"
      variable = "ec2:InstanceType"
      values   = var.allowed_instance_types
    }
  }

  # Services this lab has no reason to touch, each of which can run up a bill
  # far faster than EC2. Denying them outright is cheaper than monitoring them.
  statement {
    sid    = "NoExpensiveServices"
    effect = "Deny"
    actions = [
      "rds:*", "redshift:*", "elasticache:*", "es:*", "opensearch:*",
      "emr:*", "sagemaker:*", "eks:*", "neptune-db:*", "docdb:*",
      "kafka:*", "glue:*", "athena:*", "bedrock:*", "q:*",
      "globalaccelerator:*", "outposts:*", "braket:*",
    ]
    resources = ["*"]
  }

  # NAT gateways are ~$32/month and survive an EC2-only teardown, which makes
  # them the classic "why is my dead lab still billing me" cause. The honeynet
  # uses the default VPC and public subnets, so it needs none.
  statement {
    sid    = "NoNatGateways"
    effect = "Deny"
    actions = [
      "ec2:CreateNatGateway",
      "ec2:AllocateAddress",
      "ec2:CreateVpcEndpoint",
    ]
    resources = ["*"]
  }

  # Keep the account inside the organization, so these guardrails cannot be
  # shed by the account itself.
  statement {
    sid       = "NoEscape"
    effect    = "Deny"
    actions   = ["organizations:LeaveOrganization"]
    resources = ["*"]
  }
}

resource "aws_organizations_policy" "honeynet_guardrail" {
  name        = "${var.project}-guardrail"
  description = "Region lock, instance-size cap, and expensive-service denial for the honeynet OU."
  type        = "SERVICE_CONTROL_POLICY"
  content     = data.aws_iam_policy_document.honeynet_guardrail.json
}

resource "aws_organizations_policy_attachment" "honeynet_guardrail" {
  policy_id = aws_organizations_policy.honeynet_guardrail.id
  target_id = aws_organizations_organizational_unit.honeynet.id
}

# -----------------------------------------------------------------------------
# Emergency freeze -- created but NOT attached.
# -----------------------------------------------------------------------------
# The budget action in budgets.tf attaches this automatically when spend crosses
# the freeze threshold. Attaching it stops new compute without deleting data or
# log history, so recovery is "detach the policy", not "rebuild the lab".
data "aws_iam_policy_document" "honeynet_freeze" {
  statement {
    sid    = "FreezeCompute"
    effect = "Deny"
    actions = [
      "ec2:RunInstances",
      "ec2:StartInstances",
      "ec2:CreateVolume",
      "lambda:CreateFunction",
      "ecs:RunTask",
    ]
    resources = ["*"]
  }
}

resource "aws_organizations_policy" "honeynet_freeze" {
  name        = "${var.project}-cost-freeze"
  description = "Attached automatically by the budget action when spend crosses the freeze threshold. Detach by hand to resume."
  type        = "SERVICE_CONTROL_POLICY"
  content     = data.aws_iam_policy_document.honeynet_freeze.json
}
