# detection-lab — a detection lab with a real attack surface

A deliberately vulnerable AWS estate, and the detections that catch attacks
against it. Both halves live here and are validated against each other.

The design goal: **you change what the lab runs by editing one YAML file, never
Terraform, and you can destroy the expensive parts nightly without losing a
single log or breaking the pipeline.**

> This lab is deliberately vulnerable and internet-facing. Run it in a
> **dedicated throwaway AWS account** with billing alerts. Every password in it
> is public — never reuse one anywhere real. Operating rules: [AGENTS.md](AGENTS.md).

## What's actually running

| | Status |
|---|---|
| CloudTrail → Elastic | ingesting, 28k+ events |
| Endpoint fleet (Elastic Defend) | `edr-1` enrolled, all 7 event categories |
| Detection rules | 11, each with a recorded detonation |
| Honeynet EC2 | **not currently deployed** — `make up` to raise it |

Five of the eleven rules read honeypot service and host logs, so they stay
quiet until the honeynet is up. The CloudTrail and endpoint rules fire today.

## The idea worth stealing

Both Terraform layers and the detection rules read the **same catalog**
(`catalog/*.yaml`).

- Terraform renders containers, firewall rules and CloudWatch log groups from it.
- `detections/lib/catalog.py` derives log group names from it.

So a rule naming a log group nothing writes to **fails validation instead of
deploying into a blind spot** — and `make down` can delete every server while
every log group and all its history stays put for next time. That derivation is
about eighty lines, and it is the most valuable thing in the repo.

## Shape

| Layer | Lifecycle | Contains |
|---|---|---|
| `terraform/layers/platform/` | persistent | CloudWatch log groups, account CloudTrail, honeypot IAM role |
| `terraform/layers/honeynet/` | disposable | security group, EC2 instances |
| `terraform/org/` | persistent | OU, guardrail SCP, budget |

```
catalog/
  services.yaml     # WHAT can run: images, ports, weaknesses, log paths
  hosts.yaml        # WHICH boxes exist and which services each runs
services/<name>/    # config files that inject each weakness (mounted in)
detections/
  rules/            #   one YAML file per rule
  fleet/            #   Fleet agent + package policies, as code
  detonate/         #   Atomic Red Team + Stratus Red Team runners
  dac.py            #   validate | deploy | status | fleet-status | pipeline
stack/              # the Elastic stack that consumes all of the above
terraform/          # modules/catalog parses the YAML; layers build from it
docs/               # architecture, vulnerable services, roadmap, safety
scripts/            # check-prereqs, new-service
```

## Running it

Every Terraform command needs the S3 backend first — **once per shell**:

```bash
export AWS_REGION=us-east-1
export TF_STATE_BUCKET=$(terraform -chdir=terraform/bootstrap output -raw state_bucket)
export TF_LOCK_TABLE=$(terraform -chdir=terraform/bootstrap output -raw lock_table)
export TF_VAR_platform_state_bucket=$TF_STATE_BUCKET   # only if calling terraform directly
```

If `terraform/bootstrap` has never been applied, do that first — see
[Deploying with GitHub Actions](#deploying-with-github-actions).

```bash
scripts/check-prereqs.sh           # what's missing before a deploy fails halfway
make platform-init honeynet-init   # one-time per clone
make up                            # platform-apply then honeynet-apply
make status                        # public IPs, instance IDs, open ports
```

Give the box ~2 minutes after apply returns — user-data still installs Docker,
pulls the pinned images and starts the containers. Then:

```bash
curl -I http://<public_ip>/   # apache-legacy
nc -vz <public_ip> 22         # ssh-weak-creds banner
```

| Command | What it does |
|---|---|
| `make help` | cheat sheet from the Makefile |
| `make up` / `make down` | lab online / offline **with logs kept** |
| `make status` | instance IDs, public IPs, open ports |
| `make platform-plan` / `make honeynet-plan` | dry run |
| `make validate` | catalog, rules and Fleet policies |
| `make destroy-all` | destroys the log groups too — **history gone** |

`make down` is the nightly one: it kills everything billed per hour and leaves
the pipeline intact, so the next `make up` reuses the same log group names.

**Getting a shell:** port 22 is bait, not your door. Use Session Manager —
`aws ssm start-session --target <instance_id>`.

## Adding something attackable

A catalog edit plus an apply. You never touch a `.tf` file:

1. Add an entry to `catalog/services.yaml` — pinned `image`, `ports`, `logs`.
2. If it needs a bad config to be vulnerable, drop the file under
   `services/<name>/` and list it in `config_mounts`.
3. Add the service key to a host in `catalog/hosts.yaml`.
4. `make platform-apply` (creates its log groups), then `make honeynet-apply`.

Image tags are always pinned, never `:latest`, so findings stay reproducible.
Setting `enabled: false` stops a service while keeping everything it has logged.

Worked example: [docs/adding-a-service.md](docs/adding-a-service.md).
What each service gives an attacker: [docs/vuln-services.md](docs/vuln-services.md).

## Where the logs go

- **App log files** (Apache access/error, MySQL query log) → bind-mounted,
  tailed by the CloudWatch agent → `/honeynet/<env>/service/<service>/<name>`.
- **Host OS logs** (`messages`, `secure`, `cloud-init`, `audit`) →
  `/honeynet/<env>/host/<host>/<stream>`.
- **CloudTrail** → its own group plus S3; the `aws.cloudtrail` dataset.
- **Endpoint telemetry** (Elastic Defend) → pushed straight to Elasticsearch as
  `logs-endpoint.events.*`. Never touches CloudWatch.
- **Container stdout** → **not collected.** It stays on Docker's `json-file`
  driver. `ssh-weak-creds`, `postgres-trust-auth` and `sqli-webapp` declare
  `logs: []`, so a CloudWatch rule against them can never fire;
  `make detections-validate` warns about it.

Elastic **pulls** the CloudWatch groups with the agent's `aws-cloudwatch` input
(see `detections/fleet/`), so a compromised honeypot never needs a route to the
SIEM. Endpoints are the one thing that pushes, which is why they sit on the
trusted network and cloud hosts are observed through their control plane.

## Deploying with GitHub Actions

State lives in S3; deploys run through GitHub Actions with OIDC — no AWS keys
in GitHub.

One-time (`terraform/bootstrap/`, applied locally with admin creds): creates the
state bucket, the lock table and the OIDC deploy role, then load their names
into the `TF_STATE_BUCKET`, `TF_LOCK_TABLE` and `AWS_DEPLOY_ROLE_ARN` secrets.

```bash
cd terraform/bootstrap && terraform init && terraform apply
```

Then run the `deploy-honeynet` workflow — `plan`, `apply` or `destroy`.

## Read next

| Doc | For |
|---|---|
| [AGENTS.md](AGENTS.md) | operating rules, hard constraints, known traps |
| [docs/architecture.md](docs/architecture.md) | why it is shaped this way |
| [docs/vuln-services.md](docs/vuln-services.md) | each weakness and how to exploit it |
| [detections/README.md](detections/README.md) | writing and proving a rule |
| [docs/safety.md](docs/safety.md) | blast radius, budget, guardrails |
| [docs/roadmap.md](docs/roadmap.md) | what is built and what is next |

## Not here yet

- **A dedicated isolated VPC.** The MVP uses the account's default VPC. The
  `data-01` internal tier is scaffolded (`enabled: false`) for when you want a
  lateral-movement target in its own network.
- **A forwarder for container stdout.** Datadog was meant to be it and is still
  wired in (`datadog_enabled` defaults to `true`), but it is not in the Elastic
  path — so those three services are attack surface without telemetry.
- **Honeynet EDR.** Defend cannot ship from an untrusted host without a route to
  the stack; the plan is a local shipper writing to a write-only S3 prefix.
