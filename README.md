# Home-Lab Honeynet

Infrastructure-as-code for a small, real, internet-facing honeynet in AWS. You
run genuinely vulnerable services, attackers hit them, and the logs land in
CloudWatch where you can build detections on top.

The design goal: **you add or change what the honeypot runs by editing one YAML
file — never Terraform — and you can destroy the expensive parts nightly
without ever losing your logs or breaking the logging pipeline.**

> ⚠️ This lab is deliberately vulnerable. Run it in a **dedicated, non-production
> AWS account** with billing alerts. Never put real secrets, real data, or
> reused passwords anywhere in it.

---

## How it's shaped

Two Terraform layers, applied in order:

| Layer | Lifecycle | Contains |
|-------|-----------|----------|
| **`platform/`** | Persistent — you rarely destroy it | CloudWatch **log groups** (one per service/host log stream), the account **CloudTrail**, and the honeypot **IAM role/instance profile** |
| **`honeynet/`** | Disposable — tear down anytime | The **security group** and the **EC2 instance(s)** that actually run the honeypots |

Both layers read the same **catalog** (`catalog/*.yaml`). That's what keeps the
firewall rules and the log groups from ever drifting apart, and it's why
`make down` can delete every server while every log group — and all its history
— stays exactly where it was for next time.

The detection rules read that same catalog, so a rule can't name a log group
nothing writes to — validation fails instead of deploying into a blind spot.

```
catalog/
  services.yaml     # WHAT can run: images, ports, weaknesses, log paths
  hosts.yaml        # WHICH boxes exist and which services each runs
services/
  apache-legacy/    # config files that inject each weakness
  ...
terraform/
  modules/catalog/  # parses the YAML (creates no AWS resources)
  layers/platform/  # persistent: log groups + CloudTrail + IAM
  layers/honeynet/  # disposable: security group + EC2
detections/         # detection-as-code: rules, ingest pipeline, emulation
  rules/            #   one YAML file per rule
  detonate/         #   Atomic Red Team + Stratus Red Team runners
  dac.py            #   validate | deploy | status | preview | pipeline
stack/              # the Elastic stack that consumes all of the above
docs/               # architecture, roadmap, safety model
scripts/            # check-prereqs, new-service
```

Everything the project needs now lives in this one repo. The Elastic stack used
to sit outside it at `~/adir-stack` with no version control; it is `stack/`.

Start with [`scripts/check-prereqs.sh`](scripts/check-prereqs.sh) — it tells you
what's missing before a deploy fails halfway through.

| Read next | For |
|---|---|
| [`docs/roadmap.md`](docs/roadmap.md) | what's built, what isn't, what's blocking |
| [`docs/architecture.md`](docs/architecture.md) | why it's shaped this way, and the known gaps |
| [`docs/safety.md`](docs/safety.md) | the bait credentials and emulation blast radius |
| [`detections/README.md`](detections/README.md) | writing and proving a rule |
| [`stack/README.md`](stack/README.md) | running the SIEM |

---

## Spinning the lab up and down

Every Terraform command needs the S3 backend location first. **Run this once
per shell** — nothing below works without it:

```bash
cd ~/Desktop/Github/Home-Lab

export AWS_REGION=us-east-1
export TF_STATE_BUCKET=$(terraform -chdir=terraform/bootstrap output -raw state_bucket)
export TF_LOCK_TABLE=$(terraform -chdir=terraform/bootstrap output -raw lock_table)

# only needed if you call `terraform` directly instead of `make` --
# the Makefile sets this one for you.
export TF_VAR_platform_state_bucket=$TF_STATE_BUCKET
```

(If `terraform/bootstrap` has never been applied, do that first — see
[Deploying with GitHub Actions](#deploying-with-github-actions).)

### Spin up

```bash
make platform-init honeynet-init   # one-time per clone (or after changing modules)
make up                            # platform-apply then honeynet-apply
make status                        # public IPs, instance IDs, open ports
```

Each apply asks you to type `yes`. To skip the prompts:

```bash
terraform -chdir=terraform/layers/platform apply -auto-approve
terraform -chdir=terraform/layers/honeynet apply -auto-approve
```

Give the box ~2 minutes after apply returns — user-data still has to install
Docker, pull the images, and start the containers. Confirm it's live:

```bash
curl -I http://<public_ip>/          # apache-legacy
nc -vz <public_ip> 22                # ssh-weak-creds banner
```

### Spin down

```bash
make down          # destroys EC2 + security group. Log groups and history SURVIVE.
```

This is the one you want nightly — it kills everything that costs money per
hour and leaves the logging pipeline intact, so the next `make up` reuses the
same log group names and your saved Insights queries keep working.

```bash
make destroy-all   # ALSO deletes the log groups. Clean slate, logs gone forever.
```

### Command reference

| Command | What it does |
|---|---|
| `make help` | Prints this cheat sheet from the Makefile |
| `make platform-init` / `make honeynet-init` | One-time backend init per layer |
| `make up` | Apply platform, then honeynet — **lab online** |
| `make down` | Destroy honeynet layer only — **lab offline, logs kept** |
| `make status` | Terraform outputs: instance IDs, public IPs, open ports |
| `make platform-plan` / `make honeynet-plan` | Dry run, no changes |
| `make platform-apply` / `make honeynet-apply` | Apply one layer on its own |
| `make destroy-all` | Destroy honeynet **and** platform — logs deleted too |
| `make fmt` / `make validate` | Format and validate the Terraform |

Prereqs for all of the above: Terraform ≥ 1.6, AWS CLI configured against a
throwaway account, `make`.

### Getting a shell on the box

Port 22 is bait, not your door — don't SSH to it. Use Session Manager:

```bash
aws ssm start-session --target <instance_id>
```

Beyond that shell there is nothing to do by hand: the EC2 box installs Docker,
pulls the catalog's pinned images, injects the vuln configs, starts everything,
and wires the CloudWatch + Datadog agents from rendered user-data.

> If you enabled Datadog (`datadog_enabled = true`, the default), run
> `./scripts/set-datadog-key.sh` once before your first `make up`. The key
> lives in SSM and survives every teardown.

---

## Adding a service / making something attackable

Everything below is a **catalog edit + `make honeynet-apply`**. You never touch
a `.tf` file.

### Add a new vulnerable app to an existing box

1. Add an entry to `catalog/services.yaml` (copy an existing one). Set the
   pinned `image`, the `ports` to expose, and the `logs` to capture.
2. If it needs a bad config to be vulnerable, drop the config file under
   `services/<name>/` and list it in `config_mounts`.
3. Add the service key to a host's `services:` list in `catalog/hosts.yaml`.
4. `make platform-apply` (creates its log groups) then `make honeynet-apply`
   (the box rebuilds with the new service). Done.

### Update / bump an image

Change the `image:` tag in `catalog/services.yaml`, then `make honeynet-apply`.
The instance is replaced with the new user-data (~2 min). Because image tags are
always pinned (never `:latest`), your findings stay reproducible.

### Turn a service off but keep its history

Set `enabled: false` in `catalog/services.yaml`. The container stops running;
its log groups and everything already collected stay put.

---

## Where the logs go

- **App stdout/stderr** → **not** shipped to CloudWatch. It stays on Docker's
  `json-file` driver for an external forwarder. `ssh-weak-creds`,
  `postgres-trust-auth` and `sqli-webapp` declare `logs: []`, so a
  CloudWatch-based rule against them can never fire — `make detections-validate`
  warns about exactly this.
- **App log files** (Apache access/error, MySQL query log, …) → bind-mounted to
  the host, tailed by the CloudWatch agent → `/honeynet/<env>/service/<service>/<name>`.
- **Host OS logs** (`messages`, `secure`, `cloud-init`, `audit`) →
  `/honeynet/<env>/host/<host>/<stream>`.
- **Endpoint telemetry** (Elastic Defend on `edr-1` and any future `edr-N`) →
  pushed straight to Elasticsearch as `logs-endpoint.events.*`. This one never
  touches CloudWatch.

The CloudWatch ones are the persistent log groups in the `platform` layer, so
they outlive any teardown. The Elastic stack reads them by **pulling** with the
agent's `aws-cloudwatch` input (see `detections/fleet/`), which means a
compromised honeypot never needs a route to the SIEM — the group names never
change, so the subscription survives every rebuild.

---

## Deploying with GitHub Actions

State lives in S3 and deploys run through GitHub Actions using OIDC — no AWS
keys are stored in GitHub.

**One-time setup** (`terraform/bootstrap/`, applied locally with admin creds):
creates the S3 state bucket, the DynamoDB lock table, and the GitHub OIDC deploy
role, then loads their names into three GitHub secrets
(`TF_STATE_BUCKET`, `TF_LOCK_TABLE`, `AWS_DEPLOY_ROLE_ARN`).

```bash
cd terraform/bootstrap && terraform init && terraform apply
# copy the outputs into GitHub secrets (gh secret set ...)
```

**Deploy / destroy** — run the `deploy-honeynet` workflow (Actions tab, or
`gh workflow run deploy.yml -f action=apply`). `action` is `plan`, `apply`
(platform then honeynet), or `destroy` (honeynet then platform).

**Local runs** still work — see
[Spinning the lab up and down](#spinning-the-lab-up-and-down) for the exports
and the Makefile targets.

---

## What's intentionally not here yet

Deferred to keep the MVP small — natural next steps, not gaps:

- **A dedicated isolated VPC.** The MVP uses your account's default VPC. The
  `data-01` internal DB tier in `hosts.yaml` is scaffolded (`enabled: false`)
  for when you want a lateral-movement target in its own network.
- **The external log forwarder** for container stdout. CloudWatch gets the
  structured file logs + host OS logs; container stdout stays on Docker's
  json-file driver for a forwarder (Fluent Bit / Vector) you add later.
- **CloudTrail / cloud-attack telemetry and SIEM fan-out.** CloudWatch is the
  SIEM for now.
