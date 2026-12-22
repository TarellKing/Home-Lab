output "honeynet_account_id" {
  description = "Account id of the new dedicated honeynet account. Feed this to the bootstrap layer."
  value       = aws_organizations_account.honeynet.id
}

output "honeynet_account_role_arn" {
  description = "Role the management account assumes to administer the honeynet account."
  value       = "arn:aws:iam::${aws_organizations_account.honeynet.id}:role/OrganizationAccountAccessRole"
}

output "honeynet_ou_id" {
  description = "OU holding the honeynet account. SCPs attach here."
  value       = aws_organizations_organizational_unit.honeynet.id
}

output "freeze_policy_id" {
  description = "Cost-freeze SCP. Detach this from the OU by hand to resume compute after a freeze."
  value       = aws_organizations_policy.honeynet_freeze.id
}

output "billing_topic_arn" {
  description = "SNS topic for billing alarms. Confirm the email subscription before trusting it."
  value       = aws_sns_topic.billing.arn
}
