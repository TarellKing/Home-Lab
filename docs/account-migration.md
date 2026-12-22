# Moving the honeynet into its own account

The README has always specified a dedicated account:

> ⚠️ Run it in a **dedicated, non-production AWS account** with billing alerts.

Until now the lab ran in the organization management account. That has two
consequences worth stating plainly:

- **SCPs never apply to the management account.** Every guardrail in
  `terraform/org/organization.tf` is unenforceable there, by design of AWS.
- A deliberately vulnerable, internet-facing host shared a blast radius with
  everything else in that account.

## Why now is the cheap moment

Nothing is lost in the cut-over:

- All 23 `/honeynet/dev/*` log groups currently hold **0 bytes** — the August
  data aged out at the 90-day retention mark
- **No EC2 instances are running**
- No detection rules exist yet, so none need re-pointing

Migrating later, with months of honeypot history in CloudWatch, would mean
either abandoning that history or exporting it. Right now there is nothing to
abandon.

---

## Order of operations

### 1. Create the account and guardrails

```bash
cp terraform/org/terraform.tfvars.example terraform/org/terraform.tfvars
# fill in organization_id, alert_email, honeynet_account_email
make org-init
make org-plan     # expect: 1 to import, 13 to add, 1 to change, 0 to destroy
make org-apply
```

The one in-place change is the organization gaining `enabled_policy_types`.
If a plan ever shows a *destroy* against the organization or the account, stop —
both carry `prevent_destroy`, and a destroy plan means something is wrong.

### 2. Confirm the SNS subscription

AWS emails a confirmation link to `alert_email`. **Until you click it the
subscription sits in `PendingConfirmation` and the billing alarm delivers
nothing.** Terraform still reports success, so this is easy to miss.

Budget notifications are delivered directly to the address and need no
confirmation — only the CloudWatch alarm path goes through SNS.

### 3. Set up root access on the new account

The new account's root user has no password. Use "Forgot password" against its
root email to set one, then **enable MFA immediately** — a root user with no MFA
in an account that will host vulnerable infrastructure is the one thing this
whole migration exists to avoid.

You will rarely need it: day-to-day access is via the
`OrganizationAccountAccessRole` that Organizations creates automatically.

### 4. Bootstrap the new account

```bash
ACCOUNT_ID=$(terraform -chdir=terraform/org output -raw honeynet_account_id)
```

Assume into it, then run the bootstrap layer there.

> **Gotcha:** `terraform/bootstrap/variables.tf` sets
> `create_oidc_provider = false`, with the comment "This account ALREADY has
> one". That is true of the management account and **false of the new one**. A
> fresh account has no GitHub OIDC provider, so bootstrap must run with:
>
> ```
> -var 'create_oidc_provider=true'
> ```
>
> Without it, the deploy role is created with a trust policy pointing at an OIDC
> provider ARN that does not exist, and every workflow fails at the
> assume-role step with an unhelpful error.

This produces a new state bucket, lock table, and deploy role — all distinct
from the management account's.

### 5. Repoint GitHub secrets

The three repository secrets still point at the old account:

| Secret | New value |
|---|---|
| `AWS_DEPLOY_ROLE_ARN` | bootstrap output `deploy_role_arn` (new account) |
| `TF_STATE_BUCKET` | bootstrap output `state_bucket` |
| `TF_LOCK_TABLE` | bootstrap output `lock_table` |

Until these change, `deploy-honeynet` and `scheduled-teardown` keep acting on
the **old** account.

### 6. Re-seed the Datadog API key into SSM

**Easy to miss, and instances fail to boot cleanly without it.** The Datadog
agent container on every host fetches its API key at boot from SSM SecureString
`/honeynet/<env>/datadog/api-key`. That parameter lives in the *old* account; it
is not in Terraform state and is not copied by anything.

```bash
./scripts/set-datadog-key.sh      # reads datadog_api_key from .env
```

Run it against the **new** account. Skip it only if you set
`datadog_enabled = false`.

Note the SCP interaction: the guardrail denies `ec2:CreateVpcEndpoint`, which is
fine today because the lab uses the default VPC with public subnets and reaches
SSM over the internet gateway. If you ever move hosts into a genuinely private
subnet, they will need SSM VPC endpoints and the SCP will block them — relax it
deliberately at that point rather than being surprised.

### 7. Apply platform, then honeynet

```bash
make platform-init platform-apply
make honeynet-init honeynet-apply
```

Log groups are recreated from the catalog in the new account, with the same
`/honeynet/dev/*` paths. The Elastic agent's `log_group_name_prefix` therefore
needs no change — only its credentials do.

### 8. Repoint the Elastic agent

The `adir-stack` agent reads `/usr/share/elastic-agent/.aws/credentials`
(profile `default`), bind-mounted read-only from `/home/kingt/.aws` on the
`homelab` box. Those credentials must now authenticate to the **new** account
and carry the read-only CloudWatch policy from `HANDOVER.md`.

Note that the box has **no `aws` CLI installed**, so `aws configure` cannot be
run there — the file has to be written by hand.

Then:

```bash
docker restart adir-agent && ~/adir-stack/verify-ingest.sh
```

### 9. Verify the guardrails actually bite

Worth proving once, rather than trusting:

- Launching an `m5.large` should be denied by `SmallInstancesOnly`
- Anything in `us-west-2` should be denied by `RegionLock`
- `aws ec2 create-nat-gateway` should be denied by `NoNatGateways`

A guardrail nobody has tested is a guardrail nobody should rely on.

### 10. Clean up the old account

Once ingest is confirmed from the new account:

- Delete the 23 empty `/honeynet/dev/*` log groups
- Remove the old deploy role, OIDC provider, state bucket, and lock table
- Delete any root access keys on the management account

---

## What stays in the management account

By design:

- The organization, OUs, and SCPs
- Budgets, the billing alarm, and the SNS topic — consolidated billing means
  spend is only visible here
- The budget action's execution role

These are in `terraform/org/` and are not part of any teardown.
