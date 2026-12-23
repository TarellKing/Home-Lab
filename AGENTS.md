# AGENTS.md

Operating rules for this repository, for agents and for anyone deploying it in
their own AWS account. Read this before touching infrastructure.

## What this repo is

A deliberately vulnerable AWS estate plus the detections that catch attacks
against it. Two halves that must stay in step:

- **The honeynet** — EC2 hosts running genuinely exploitable services, defined
  declaratively in `catalog/`, built by `terraform/`.
- **Detection-as-code** — rules in `detections/rules/`, validated and pushed to
  Elastic by `detections/dac.py`.

The link between them is the point. `detections/lib/catalog.py` derives log
group names from the same `catalog/*.yaml` Terraform reads, so a rule that
points at a log group no service produces **cannot be committed**. Preserve
that property. It is the most valuable thing here.

## Safety contract

This repo stands up real, unpatched, internet-facing vulnerabilities.

- Deploy it **only in a dedicated throwaway account**, never one holding
  anything you care about, and never in an account with production access.
- Every credential in `catalog/` and `services/` is public and known. Never
  reuse any of them anywhere real.
- The hosts are disposable by design. Treat any deployed host as compromised.
- This is a **public repository**. No account IDs, no real email addresses, no
  bucket or role names from a live account, no keys or tokens — in code,
  comments, commit messages or docs. Use placeholders.

## Hard rules

**1. Infrastructure is Terraform, never imperative `aws` CLI calls.**
Write a `.tf` file and apply it. CLI-created resources are invisible to state,
unreviewable in a diff, and not reliably destroyable — which matters doubly for
infrastructure that is supposed to be torn down after every session.

Read-only `aws` calls for verification are fine and encouraged:
`sts get-caller-identity`, `logs describe-log-groups`,
`organizations list-accounts`. The rule is about creating and changing
resources, not inspecting them.

**2. Cost stays near zero.** Nothing runs when it is not being used. Hosts are
`enabled: false` in `catalog/hosts.yaml` by default; flip one on, test, flip it
back. Log groups and their history persist across teardown, so destroying
compute loses no telemetry. Check `docs/safety.md` for the budget and billing
alarm before raising any instance count.

**3. Prefer the smallest thing that meets the ask.** Default to data-source
lookups over creating infrastructure, and bake config into `user_data` over
standing up new services. If something needs more than that, say so explicitly
and let the owner decide rather than building it.

**4. Never commit secrets.** `.gitignore` covers `*.tfstate*`,
`terraform.tfvars`, `.env`, `*.pem`, `*.key`. Secrets belong in SSM
SecureString, fetched at boot — see `scripts/set-datadog-key.sh` for the
pattern. Never use `aws_iam_access_key`: it writes the secret into state.

## Repo map — and what actually consumes what

| Path | Consumed by | Role |
|---|---|---|
| `catalog/services.yaml`, `catalog/hosts.yaml` | `terraform/modules/catalog` **and** `detections/lib/catalog.py` | the source of truth |
| `services/<name>/` | `terraform/layers/honeynet/compute.tf` | real config files mounted into containers |
| `terraform/layers/platform/` | — | persistent: log groups, CloudTrail, IAM |
| `terraform/layers/honeynet/` | — | disposable: security group, EC2 |
| `terraform/org/` | — | org guardrails, OU, SCP, budget |
| `detections/rules/` | `dac.py` | one YAML file per rule |
| `detections/fleet/` | `dac.py fleet-status` | Fleet agent and package policies, as code |
| `stack/` | — | the Elastic stack that consumes all of the above |

If you add a directory, add it here and say what reads it. A directory nothing
reads is a directory that silently goes stale — a `library/` of paste-ready
catalog stubs existed here and drifted from the catalog on 6 of 7 entries
before being deleted.

## Lifecycle

```bash
scripts/check-prereqs.sh     # what's missing before a deploy fails halfway
make validate                # catalog + rules + fleet policies
make platform-apply          # log groups, CloudTrail, IAM  (persistent)
make honeynet-apply          # security group + EC2          (disposable)
make status                  # public IPs
make down                    # destroy the disposable layer only
```

Apply order matters: `platform` creates the log groups `honeynet` writes to.
Deploys run through GitHub Actions with OIDC — no AWS keys in GitHub.

## The catalog contract

A service entry declares its image, weakness, ports, config mounts and log
files. Two things follow automatically:

- Terraform renders its container and CloudWatch agent config.
- `detections/lib/catalog.py` derives the log group paths, which rules scope on.

So changing a log file name in the catalog changes which log group exists and
which rules can match. Run `make validate` after any catalog edit — it is what
catches a rule pointing at a stream that no longer exists.

**Container stdout is not collected.** Services declaring `logs: []`
(`ssh-weak-creds`, `postgres-trust-auth`, `sqli-webapp`) write to stdout, and
no forwarder in the current path picks it up. A rule written against those
cannot fire. `make detections-validate` warns about this; believe it.

## Detections contract

Every rule declares the telemetry it reads, and that declaration is checked:

| `source:` | Index |
|---|---|
| `service:` + `stream:` | `logs-aws.cloudwatch_logs-*` |
| `host:` + `stream:` | `logs-aws.cloudwatch_logs-*` |
| `cloudtrail: true` | `logs-aws.cloudtrail-*` |
| `endpoint: <category>` | `logs-endpoint.events.*` |

Rules are proved, not assumed. A rule lands with a detonation recorded in its
`detonate:` block — Atomic Red Team for host techniques, Stratus Red Team for
the AWS control plane, or real internet scanning for the Apache CVEs. "It
deployed without error" is not evidence it fires.

`dac.py` never deletes rules it does not own: Elastic's ~1,350 prebuilt rules
are `immutable: true` and must never be treated as orphans.

## Traps that have cost real time

- **Elastic Basic licence allows exactly one output for all Fleet-managed
  agents.** Per-policy outputs need Platinum. A host needing a different output
  must run a standalone agent.
- **Elastic Defend pushes only.** Its outputs are Elasticsearch, Logstash and
  Kafka — there is no S3 or file output, so an endpoint needs a network route
  to the stack. That constraint drives the whole topology.
- **Fleet endpoints must be reachable from outside the compose network.**
  Docker-internal names like `es:9200` resolve nowhere for an external agent.
- **Defend event filters are Fleet artifacts, not package policy**, so
  `dac fleet-status` cannot see them. Adding them in the UI creates untracked
  configuration.
- **YAML 1.1: bare `off` parses as `false`.** Quote Defend protection modes.
- **`.terraform.lock.hcl` conflicts between machines** are platform hashes, not
  real conflicts. Regenerate for both rather than picking a side:
  `terraform -chdir=<root> providers lock -platform=linux_amd64 -platform=darwin_arm64`

## Before you finish

- `make validate` passes.
- No secret, account ID or real hostname added to a tracked file.
- Docs that describe what you changed are updated in the same commit — this
  repo has had README and `docs/architecture.md` contradict each other on
  whether container stdout reaches CloudWatch, and a reader who believed the
  wrong one would write a rule that could never fire.
- Anything you deployed is torn back down, or deliberately left up and said so.
