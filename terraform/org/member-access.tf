# =============================================================================
# MEMBER ACCOUNT ACCESS  --  a way into the honeynet account that is not root.
# =============================================================================
# Organizations creates every member account with an OrganizationAccountAccessRole
# that the management account can assume. The catch: a ROOT user cannot assume
# a role. Root is not an IAM principal, so `sts:AssumeRole` from root fails with
# "Roles may not be assumed by root accounts" no matter what the role trusts.
#
# That leaves two ways into a fresh member account:
#
#   1. Sign in as that account's own root -- needs a password reset on its root
#      email, and AWS now requires MFA before root can be used programmatically.
#   2. An IAM user HERE, in the management account, whose only power is to
#      assume that role. This file.
#
# (2) is the one that does not depend on a browser, and it is the first step
# away from using root for day-to-day work -- which has blocked this lab
# repeatedly. IAM Identity Center is the better long-term answer; this is the
# smallest thing that unblocks a bootstrap.
#
# DELIBERATELY NOT HERE: the access key. aws_iam_access_key would write the
# secret into Terraform state in plaintext, and this layer keeps state in a
# local file. Create the key yourself in the console or with
# `aws iam create-access-key`, and the secret never touches state or this repo.
# =============================================================================

variable "enable_member_access_user" {
  description = <<-EOT
    Create an IAM user in the management account that may assume
    OrganizationAccountAccessRole in the honeynet member account.

    Off by default: this mints a long-lived identity, and it is only worth
    having while the member account has no other usable access path. Once
    IAM Identity Center is set up, delete it.
  EOT
  type        = bool
  default     = false
}

locals {
  member_access_user_name = "${var.project}-member-access"

  # Organizations always names this role OrganizationAccountAccessRole unless
  # the account was created with role_name set to something else -- account.tf
  # pins it, so this stays in step.
  member_admin_role_arn = "arn:aws:iam::${aws_organizations_account.honeynet.id}:role/OrganizationAccountAccessRole"
}

resource "aws_iam_user" "member_access" {
  count = var.enable_member_access_user ? 1 : 0

  name = local.member_access_user_name
  path = "/"

  tags = {
    Purpose = "assume-role-into-honeynet-account"
    Scope   = "bootstrap-only"
  }
}

data "aws_iam_policy_document" "member_access" {
  count = var.enable_member_access_user ? 1 : 0

  # The entire permission set: assume one role, in one account. This user can
  # do nothing else in the management account -- no IAM, no S3, no EC2.
  statement {
    sid       = "AssumeHoneynetAccountAdmin"
    effect    = "Allow"
    actions   = ["sts:AssumeRole"]
    resources = [local.member_admin_role_arn]
  }
}

resource "aws_iam_user_policy" "member_access" {
  count = var.enable_member_access_user ? 1 : 0

  name   = "assume-honeynet-account"
  user   = aws_iam_user.member_access[0].name
  policy = data.aws_iam_policy_document.member_access[0].json
}

output "member_access_user" {
  description = "IAM user that can assume into the honeynet account, if enabled."
  value       = var.enable_member_access_user ? aws_iam_user.member_access[0].name : null
}

output "member_access_profile_snippet" {
  description = <<-EOT
    Append to ~/.aws/config after creating an access key for the user and
    running `aws configure --profile honeynet-admin-src` with it.
  EOT
  value = var.enable_member_access_user ? trimspace(<<-EOT
    [profile honeynet-admin]
    role_arn       = ${local.member_admin_role_arn}
    source_profile = honeynet-admin-src
    region         = ${var.aws_region}
  EOT
  ) : null
}
