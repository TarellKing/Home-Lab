# =============================================================================
# The platform/honeynet contract.
# =============================================================================
# The honeynet layer reads these via terraform_remote_state. Treat this file as
# a published interface: adding is free, renaming breaks the other layer.

output "instance_profile_name" {
  description = "Instance profile attached to every honeypot host."
  value       = aws_iam_instance_profile.honeypot.name
}

output "log_group_names" {
  description = "Catalog key -> CloudWatch log group name. The honeynet renders the agent config from this."
  value       = { for k, v in aws_cloudwatch_log_group.honeynet : k => v.name }
}

output "environment" {
  value       = var.environment
  description = "Environment slug this platform serves."
}

output "aws_region" {
  value       = var.aws_region
  description = "Region."
}

output "cloudtrail_log_group_name" {
  description = "CloudWatch log group carrying the account audit trail. Point the Elastic integration's aws.cloudtrail data stream (aws-cloudwatch input) at this. Null when enable_cloudtrail is false."
  value       = var.enable_cloudtrail ? aws_cloudwatch_log_group.cloudtrail[0].name : null
}

output "cloudtrail_bucket_name" {
  description = "S3 bucket holding the raw trail files. Use this if you later move to the S3 + SQS ingest path."
  value       = var.enable_cloudtrail ? aws_s3_bucket.cloudtrail[0].id : null
}
