variable "project" {
  description = "Project slug used for naming."
  type        = string
  default     = "home-lab-honeynet"
}

variable "aws_region" {
  description = <<-EOT
    Region for SNS and the billing alarm. Must be us-east-1: the AWS/Billing
    EstimatedCharges metric is only published there, regardless of where spend
    actually happens.
  EOT
  type        = string
  default     = "us-east-1"

  validation {
    condition     = var.aws_region == "us-east-1"
    error_message = "Billing metrics only exist in us-east-1."
  }
}

variable "alert_email" {
  description = <<-EOT
    Where budget and billing alarms are delivered. NO DEFAULT ON PURPOSE -- this
    repository is public, so the address must never be committed. Supply it via
    a gitignored terraform.tfvars, or TF_VAR_alert_email.

    AWS sends a confirmation link to this address; the subscription stays
    "PendingConfirmation" and delivers nothing until you click it.
  EOT
  type        = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.alert_email))
    error_message = "alert_email must be a valid email address."
  }
}

variable "honeynet_account_email" {
  description = <<-EOT
    Root-user email for the NEW dedicated honeynet account. Must be an address
    that has never been used for an AWS account. Gmail sub-addressing works and
    is the usual trick here, e.g. you+honeynet@gmail.com.

    This is effectively permanent: closing an AWS account takes 90 days and the
    email cannot be reused for a new account in the meantime. No default.
  EOT
  type        = string

  validation {
    condition     = can(regex("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", var.honeynet_account_email))
    error_message = "honeynet_account_email must be a valid email address."
  }
}

variable "honeynet_account_name" {
  description = "Display name of the member account in the Organizations console."
  type        = string
  default     = "honeynet-nonprod"
}

variable "monthly_budget_usd" {
  description = <<-EOT
    Monthly cost budget in USD for the honeynet account. With the nightly
    teardown working, real spend is a few dollars; 25 leaves headroom for a
    forgotten weekend without being so high it never fires.
  EOT
  type        = number
  default     = 25

  validation {
    condition     = var.monthly_budget_usd > 0
    error_message = "monthly_budget_usd must be positive."
  }
}

variable "freeze_threshold_percent" {
  description = <<-EOT
    Percent of the budget at which the SCP freeze is applied automatically.
    This is the hard backstop -- above this, the honeynet OU loses the ability
    to launch or start EC2 instances until you detach the policy.
  EOT
  type        = number
  default     = 150
}

variable "allowed_instance_types" {
  description = "EC2 instance types the honeynet OU may launch. Keep these small."
  type        = list(string)
  default     = ["t3.micro", "t3.small", "t3.medium", "t4g.micro", "t4g.small"]
}

variable "tags" {
  description = "Extra tags merged into every resource."
  type        = map(string)
  default     = {}
}

variable "organization_id" {
  description = <<-EOT
    Existing AWS Organizations id, e.g. o-xxxxxxxxxx, used by the import block
    that adopts the organization. No default: this repository is public, and
    organization and account identifiers are useful to an attacker enumerating
    a target. Supply via gitignored terraform.tfvars or TF_VAR_organization_id.

    Find it with: aws organizations describe-organization --query Organization.Id
  EOT
  type        = string

  validation {
    condition     = can(regex("^o-[a-z0-9]{10,32}$", var.organization_id))
    error_message = "organization_id must look like o-xxxxxxxxxx."
  }
}
