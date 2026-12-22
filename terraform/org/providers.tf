# Runs against the ORGANIZATION MANAGEMENT account, not the
# honeynet account. Consolidated billing means budgets and billing alarms must
# live here to see spend across every member account.
provider "aws" {
  region = var.aws_region

  default_tags {
    tags = merge({
      Project   = var.project
      Layer     = "org"
      ManagedBy = "terraform"
      Lifecycle = "permanent"
    }, var.tags)
  }
}
