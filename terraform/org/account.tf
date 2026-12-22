# =============================================================================
# THE DEDICATED NON-PRODUCTION ACCOUNT
# =============================================================================
# The README has always said this lab belongs in its own account:
#
#   > Run it in a dedicated, non-production AWS account with billing alerts.
#
# Until now it ran in the management account alongside other projects, which
# means a compromise of a deliberately vulnerable host sat in the same blast
# radius as everything else, and no SCP could constrain it (SCPs never apply to
# the management account).
#
# Now is the cheapest possible moment to move: the honeynet log groups are all
# 0 bytes and no instances are running, so nothing is lost in the cut-over.
# =============================================================================

resource "aws_organizations_account" "honeynet" {
  name  = var.honeynet_account_name
  email = var.honeynet_account_email

  # Lands directly in the guarded OU, so the SCP applies from the moment the
  # account exists rather than after a later move.
  parent_id = aws_organizations_organizational_unit.honeynet.id

  # The role the management account assumes to administer this account. This is
  # how Terraform will reach in to run the bootstrap/platform/honeynet layers.
  role_name = "OrganizationAccountAccessRole"

  # Deliberately false. `terraform destroy` will only DETACH the account from
  # the organization, never close it. Closing is a 90-day irreversible process
  # and the root email cannot be reused in the meantime -- not something a
  # stray destroy should be able to trigger.
  close_on_deletion = false

  lifecycle {
    prevent_destroy = true

    # AWS populates these server-side; they are not ours to manage.
    ignore_changes = [role_name, iam_user_access_to_billing]
  }
}
