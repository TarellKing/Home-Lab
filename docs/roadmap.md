# Roadmap

Recovered from the August structure (`9bf5788`) and brought up to date
2026-12-21. Checkboxes reflect what is actually in the repo, which is not the
same as what is deployed — **nothing has ever been applied to AWS**. There is
no Terraform state anywhere.

## Phase 0 — Foundation

- [x] Terraform project skeleton — two layers (`platform` persistent,
      `honeynet` disposable) both driven by `catalog/*.yaml`
- [x] Remote state backend — S3 + DynamoDB lock, created by `terraform/bootstrap`
- [x] GitHub Actions OIDC role for deploys
- [x] Security groups — derived from catalog `ports` blocks
- [x] Central audit bucket — added 2026-12-21 with CloudTrail
- [x] CloudTrail — added 2026-12-21, management events, delivered to both S3
      and a CloudWatch log group
- [x] EC2 instance role — instance profile with `AmazonSSMManagedInstanceCore`
- [x] Makefile workflow
- [ ] **VPC, subnets, routing** — not created. The honeynet layer looks up the
      **default VPC** (`data.aws_vpc.default`) and places every host in
      `data.aws_subnets.default.ids[0]`. See the gap below.
- [ ] VPC Flow Logs — not present

### Known gap: there is no network segmentation

`catalog/hosts.yaml` declares `edge-01` as `subnet: public` and `data-01` as
`subnet: private`, but that field only controls
`associate_public_ip_address`. Both hosts land in the *same* default subnet.

This matters because the lateral-movement story — attacker lands on the edge,
pivots to the internal data tier — is the most valuable thing this lab can
demonstrate, and right now the network does not enforce the boundary it
describes. The `exposure: internal` security group rules do restrict access,
so it is not wide open, but "private subnet" is currently aspirational.

Closing it means a real VPC with public/private subnets and a NAT path, which
is also the single biggest cost increase on this list (NAT gateways are not
cheap). Worth doing deliberately rather than by accident.

## Phase 1 — Realistic Company Surface

- [ ] Containerized fake CRM — design notes in [planned-services.md](planned-services.md)
- [ ] Internal API service
- [ ] Synthetic employee/customer documents
- [ ] Structured app logs
- [ ] DNS names that look like a small company

Nothing here has started. The services that exist (`apache-legacy`,
`ssh-weak-creds`, `mysql-default-creds`, `redis-no-auth`,
`postgres-trust-auth`) are deliberately vulnerable bait, not a company
surface. The distinction is in [architecture.md](architecture.md).

## Phase 2 — Honey Identity and Data

- [ ] Canary IAM access keys with narrow permissions
- [ ] Fake S3 datasets
- [ ] Fake CI/CD artifacts
- [ ] Honey environment files and config files

Design rules in [planned-services.md](planned-services.md).

## Phase 3 — Detection Engineering

- [x] Detection-as-code pipeline — `detections/`, rules in YAML, catalog-derived
      log groups, idempotent deploy, drift detection
- [x] Ingest pipeline — raw CloudWatch text parsed to ECS fields
- [x] App-layer detections — 3 Apache rules (CVE-2021-41773 traversal, CGI RCE,
      scanner enumeration)
- [x] Host detections — 2 (sshd password guessing, local account creation)
- [x] CloudTrail detections — 5 (logging disabled, IAM admin sequence, EBS
      snapshot sharing, bulk secret retrieval, enumeration burst)
- [x] Detection tests — every rule declares the technique that proves it; CI
      fails if one does not
- [ ] **Rules confirmed firing on real data** — not yet. All ten are deployed
      and accepted by the detection engine, but none has ever matched a
      document, because no telemetry has been ingested.
- [ ] VPC Flow detections — blocked on Phase 0 flow logs
- [ ] ATT&CK coverage map

## Phase 4 — Unpredictable Adversarial Activity

- [x] Atomic Red Team wiring — host techniques via SSM, curated catalogue
- [x] Stratus Red Team wiring — AWS control-plane techniques, account guard
- [x] Negative tests — techniques that should *not* match, to prove rules are
      specific rather than greedy
- [ ] Randomized, non-deterministic attack paths
- [ ] Scheduled/unattended exercises

## Phase 5 — AI SecOps

- [ ] Investigation runbooks — partially: each rule carries a triage guide
- [ ] LLM-assisted event summarization
- [ ] Agentic triage workflows with safety boundaries

The `redteam-agent` repo is separate work and not part of this roadmap.

## What is actually blocking progress

One thing: **AWS credentials.** No `~/.aws/credentials`, so nothing can be
deployed, no telemetry can flow, and no rule can be confirmed. Everything above
that is checked is checked in the repo, not in the account.
