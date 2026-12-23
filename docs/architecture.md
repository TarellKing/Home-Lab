# Architecture Notes

Recovered from `9bf5788` and rewritten for the current structure. The original
described a "Milestone 1 safe cloud skeleton" with a static nginx page and
`terraform/environments/dev` + per-concern modules. That layout was replaced in
the August restructure; the Design Constraints section below survived intact
because it was right.

## The shape

Three Terraform roots, applied in order, plus a SIEM and a rule set.

```
catalog/*.yaml          <- single source of truth
      |
      +-- terraform/bootstrap        S3 state bucket, DynamoDB lock, OIDC role
      |         (local state; creates the backend everything else uses)
      |
      +-- terraform/layers/platform  log groups, CloudTrail, IAM
      |         PERSISTENT. You rarely destroy this.
      |
      +-- terraform/layers/honeynet  security groups, EC2
      |         DISPOSABLE. Tear down freely; logs survive.
      |
      +-- detections/                rules, derived from the same catalog
                |
                v
            stack/                   Elasticsearch, Kibana, Fleet
```

## Why the catalog matters

One entry in `catalog/services.yaml` drives the container, the security group
rules, the CloudWatch log groups, the agent tail config, the bind mounts and
the config overlay. You never edit a Terraform module to add a service.

`detections/lib/catalog.py` is a deliberate mirror of
`terraform/modules/catalog/main.tf`: both derive log group paths from the same
YAML by the same rules. That is what makes it impossible to write a detection
rule pointing at a log group nothing writes to — validation fails instead.

The two must be kept in step by hand. The constants at the top of `catalog.py`
say so explicitly.

## Why two layers

So that destroying the lab does not destroy its history. Log groups, CloudTrail
and IAM live in `platform`; the EC2 instance and its security group live in
`honeynet`. `make down` removes the attack surface and keeps every log group,
every saved query and every dashboard pointed at them.

A service toggled `enabled: false` keeps its log group too. That is why the
platform layer creates groups for disabled hosts as well.

## Telemetry paths

Four, and they are genuinely different surfaces:

| Path | Carries | Reaches |
|---|---|---|
| Service file logs | what attackers do to the apps | CloudWatch |
| Host OS logs | what happens on the instance | CloudWatch |
| CloudTrail | what is done to the **account** | CloudWatch + S3 |
| Elastic Defend | what runs on an **endpoint** | Elasticsearch (direct) |

The fourth is the only one that pushes. Defend ships straight to
Elasticsearch — it has no S3 or file output — so any host running it needs a
network route to the stack. That is why endpoints live on the home network and
cloud hosts are observed through their control plane instead.

Container **stdout does not reach CloudWatch** — it stays on Docker's
json-file driver for an external forwarder. That is a deliberate choice in the
catalog module, and it has a consequence worth repeating: `ssh-weak-creds`,
`postgres-trust-auth` and `sqli-webapp` declare `logs: []`, so their output is
invisible to any CloudWatch-based rule.

## Design Constraints

Unchanged from the original, still correct:

- No real data or credentials
- Dedicated non-production AWS account recommended
- Keep services cheap and disposable
- Prefer Terraform for cloud resources
- Prefer config management, images and containers over large Terraform
  `user_data`

## Known structural gaps

- **No VPC.** The honeynet layer looks up the default VPC and places every host
  in `data.aws_subnets.default.ids[0]`. `subnet: private` in the catalog only
  removes the public IP; it does not isolate the host. See
  [roadmap.md](roadmap.md).
- **No VPC Flow Logs**, so there are no network-layer detections.
- **auditd is unconfigured**, so host-level process and file telemetry is thin
  on a stock Amazon Linux image.
- **Two rule formats were briefly in play.** The recovered Sigma rule was
  ported into the native format rather than kept alongside it — one format is
  worth more than portability here, given everything deploys through
  `detections/dac.py`. If you later want Sigma as the source of truth, that is
  a deliberate switch, not a drift.

## Future Milestones

Superseded by [roadmap.md](roadmap.md), which tracks the same ideas against
what is actually built.
