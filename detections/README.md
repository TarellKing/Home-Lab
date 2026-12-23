# Detections

Detection rules for the honeynet, kept as code and deployed from this repo.

The organising idea is the same one the Terraform uses: **the catalog is the
single source of truth.** A rule never hardcodes a log group name. It names a
service and a stream, and `detections/lib/catalog.py` derives the path from
`catalog/*.yaml` using the same rules as `terraform/modules/catalog`. If the
two ever disagree, validation fails instead of deploying a rule that watches a
log group nobody writes to.

The second idea: **every rule must declare how it is proved.** Each rule file
carries a `detonate:` block naming the technique that makes it fire. CI fails
if a rule has no such block, because a detection nobody has ever seen trigger
is a guess.

The third idea: **the input that feeds a rule is code too.** The Fleet package
policies in `fleet/` decide which log groups reach the stack and under which
dataset. They used to live only in the running cluster, which meant a stack
rebuild silently lost them — and a wrong one cannot be fixed downstream,
because a rule scoped on `event.dataset == "aws.cloudtrail"` cannot fire if
the agent ships the same bytes as `aws.cloudwatch_logs`, and the agent reports
healthy either way.

---

## Layout

```
detections/
  dac.py                    the CLI
  lib/
    catalog.py              log group derivation (mirrors the Terraform module)
    rules.py                rule loading, validation, rendering
    kibana.py               detection engine + Elasticsearch client
    fleet.py                Fleet package policy loading, validation, drift
  pipelines/
    logs-aws.cloudwatch_logs@custom.json
  fleet/*.yml               one Fleet package policy per file
  rules/*.yml               one rule per file
  detonate/
    techniques.yml          approved emulation techniques
    atomic.sh               host techniques, via SSM
    stratus.sh              AWS control-plane techniques
```

## Setup

Credentials come from the environment, never from a file in the repo:

```bash
set -a; . stack/.env; set +a
export KIBANA_URL=http://localhost:5601
export ELASTICSEARCH_URL=http://localhost:9200
```

Then:

```bash
make detections-validate     # no network, safe anywhere: rules AND Fleet policies
make fleet-apply             # upsert the Fleet package policies
make detections-pipeline     # install the ingest pipeline (once)
make detections-deploy       # upsert all rules
make fleet-status            # Fleet: git vs live
make detections-status       # rules: git vs deployed
```

That order is the order the data flows in: Fleet decides what arrives, the
pipeline parses it, the rules read it. Rebuilding the stack means running all
four.

`deploy` is idempotent. It upserts by `rule_id`, so running it twice changes
nothing and editing a rule in Kibana then redeploying restores git as truth.
`make detections-status` reports drift in both directions.

---

## Where the telemetry comes from

Three independent paths, and rules declare which one they read:

| `source:` | Index | Fleet input | Carries |
|---|---|---|---|
| `service:` + `stream:` | `logs-aws.cloudwatch_logs-*` | `fleet/service-logs.yml` | What attackers do to the honeypot services |
| `host:` + `stream:` | `logs-aws.cloudwatch_logs-*` | `fleet/host-logs.yml` | What happens on the instance OS |
| `cloudtrail: true` | `logs-aws.cloudtrail-*` | `fleet/cloudtrail.yml` | What is done to the AWS account |
| `endpoint: <category>` | `logs-endpoint.events.*` | `fleet/corp-endpoints.yml` | What runs on a corporate endpoint |

`endpoint:` names one Defend event category — `process`, `network`, `file`,
`registry`, `library`, `api` or `security` — and the rule is scoped to that one
data stream. Unscoped, a process rule would wake for every DNS answer on every
endpoint.

That third row is a different attack surface, not a nicety. An actor who
steals the instance role and starts calling IAM leaves no trace at all in a
web access log.

### The gap you need to know about

`make detections-validate` prints this, and it is not cosmetic:

```
warn   services with no CloudWatch log group (stdout only):
         - postgres-trust-auth
         - sqli-webapp
         - ssh-weak-creds
```

Those services declare `logs: []` in the catalog. Per the deliberate design in
`terraform/modules/catalog/main.tf`, container stdout stays on Docker's
json-file driver for an external forwarder and **never reaches CloudWatch**.
So the SSH honeypot — the best brute-force telemetry in the lab — is invisible
to any CloudWatch rule.

`sqli-webapp` is the same story and the more annoying one, because the
injection attempt itself is what you would most want to alert on. It is
partly recoverable: the app relays its queries to `webapp-db`, whose MySQL
general query log **is** shipped, so a `' UNION SELECT ...` payload lands
verbatim in `/honeynet/<env>/service/webapp-db/general` even though the HTTP
request that carried it does not. Detecting the injection at the database
rather than at the web tier is the available move until the app gets a file
log.

`host_sshd_password_bruteforce` therefore watches `/var/log/secure`, which is
the *host's* sshd, not the honeypot container. Closing the gap properly means
either adding a file log to the catalog entry or ingesting the forwarder's
copy. Until then the rule's description says plainly what it does and does not
cover.

### Ingest pipeline

Raw CloudWatch lines are unstructured text. `pipelines/` holds a custom ingest
pipeline that groks them into ECS fields — `source.ip`, `url.original`,
`http.response.status_code`, `user.name`, `event.outcome` — so rules match
structured fields instead of substrings of `message`.

It is named `logs-aws.cloudwatch_logs@custom`, which is the hook Elastic calls
at the end of the integration's own pipeline. That means it survives
integration upgrades. Routing is by log group *suffix*, so it is independent of
the environment slug.

One consequence worth knowing: the pipeline runs at ingest, so changing it does
not reparse documents already indexed. Reindex if you need old data to match a
new field.

### Fleet inputs

`fleet/` holds one file per Elastic Fleet package policy on the `adir-aws`
agent policy. **Fleet policy is code**: the live cluster is no longer the only
place the ingest wiring exists, and a rebuilt stack is reconstructed from
these files rather than from memory.

| File | Policy | Subscribes to | Dataset |
|---|---|---|---|
| `cloudtrail.yml` | `adir-aws-cloudtrail` | `/honeynet/<env>/cloudtrail` (exact) | `aws.cloudtrail` |
| `service-logs.yml` | `adir-aws-cloudwatch` | `/honeynet/<env>/service/` (prefix) | `aws.cloudwatch_logs` |
| `host-logs.yml` | `adir-aws-host-logs` | `/honeynet/<env>/host/` (prefix) | `aws.cloudwatch_logs` |

```bash
make fleet-status                          # drift report, read-only
python3 detections/dac.py fleet-apply --dry-run
make fleet-apply                           # idempotent upsert
```

`fleet-apply` creates a policy when it is absent and updates it when present,
keyed on the `id:` in the file — so git owns the identifier, and applying
twice changes nothing but the revision counter. `fleet-status` compares only
what the files declare; `compiled_stream`, stream ids and revisions are things
Fleet derives on read, and comparing them would make every policy look
permanently dirty.

Like a rule, a policy file never writes a log group path. It names the
subscription — `cloudtrail: true`, `service_prefix: true`, `host_prefix: true`
— and `lib/catalog.py` resolves it for the current `--env`. The prefixes are
sliced off the same templates the rules resolve concrete paths from, so a
Fleet input cannot quietly stop covering the groups the rules read. Setting
`log_group_name` or `log_group_name_prefix` by hand is a validation error.

**Why three inputs and not one.** The prefixes must stay disjoint. A single
`/honeynet/<env>/` prefix also matches the CloudTrail log group, so every
CloudTrail event would arrive twice — once parsed as `aws.cloudtrail` by the
cloudtrail input and once raw as `aws.cloudwatch_logs` by the prefix one,
quietly breaking any rule that counts events. `make detections-validate`
fails if any two subscriptions overlap, so collapsing them is caught in CI
with no cluster to talk to.

Two things about the Fleet package policy API worth knowing before editing
`lib/fleet.py`, both documented in its module docstring because both cost real
time:

1. The API accepts a *simplified* format (inputs as an object, vars as bare
   scalars) and a *full* format (inputs as an array, vars as
   `{type, value}`). It does not accept a mix, and the error for a mix does
   not say so. This tooling always emits the full format, which is also what
   the API returns on read.
2. Creating through the simplified format triggers validation of inputs the
   policy does not even enable — the `aws` package's securityhub, inspector
   and guardduty inputs each demand required vars, and the create is rejected
   for missing vars on inputs that are switched off. The full format does not
   do this.

---

## Writing a rule

```yaml
id: <uuid>                  # becomes rule_id; stable forever, never reuse
name: Short imperative title
type: query                 # query | threshold | eql | new_terms
language: kuery
severity: high
risk_score: 73
interval: 5m
lookback: 1m

tags: [honeynet, <service>, <technique>]

source:
  service: apache-legacy
  stream: access

description: >-
  What this catches and why it is worth catching. Say what makes it
  distinguishable from normal, not just what it matches.

query: >-
  http.response.status_code: 200

false_positives:
  - What will trip this that is not an attack, and how to tell.

investigation: >-
  ## Triage
  Numbered steps. What to read first, what changes the severity,
  what to do about it.

detonate:
  tool: atomic-red-team     # atomic-red-team | stratus-red-team | none
  technique: T1136.001
```

The renderer prefixes the query with the source constraint, so the `query:`
field contains only the detection logic. For `eql` rules, embed `__SCOPE__`
where the constraint belongs and it is substituted at render time.

Check your work before deploying:

```bash
python3 detections/dac.py render <rule-file-stem>
```

---

## Proving a rule fires

Rules are exercised with real adversary emulation. There is no synthetic
document generator in this repo, deliberately — events you generate yourself
match your own assumptions about the schema, so rules written against them
pass tests that mean nothing.

```bash
make detonate-list
```

### Atomic Red Team — host techniques

Runs **on** the honeynet instance via SSM Session Manager. The honeynet has no
EC2 keypair by design, so SSM is the only way in. Port 22 on that host is the
`ssh-weak-creds` honeypot container, not host SSH.

```bash
./detections/detonate/atomic.sh --bootstrap        # once per instance
./detections/detonate/atomic.sh T1136.001
./detections/detonate/atomic.sh --cleanup T1136.001
```

### Stratus Red Team — AWS control plane

Runs **locally** against the AWS account and lands in CloudTrail.

```bash
./detections/detonate/stratus.sh --install
export STRATUS_ACCOUNT_ID=<your lab account id>
./detections/detonate/stratus.sh aws.persistence.iam-create-admin-user
./detections/detonate/stratus.sh --cleanup aws.persistence.iam-create-admin-user
```

Three things to be careful about:

1. **It warms up real infrastructure and bills for it.** Always clean up.
   `./stratus.sh --status` shows what is still warm.
2. **It needs broad credentials** — far more than the read-only CloudWatch
   policy the ingest pipeline uses. Use a separate profile, and never point it
   at an account that matters. The `STRATUS_ACCOUNT_ID` guard makes you name
   the target explicitly.
3. **Only techniques in `techniques.yml` run.** Both tools ship destructive
   tests; the runners will not take an arbitrary identifier from the command
   line, and anything rated `destructive` additionally needs
   `ALLOW_DESTRUCTIVE=1`.

### Then verify

```bash
make detections-preview          # all rules
python3 detections/dac.py preview host_local_account_created
```

`preview` uses the detection engine's own preview API — it runs the real rule
against real data and reports how many signals it would create, without
writing any. Allow a couple of minutes for CloudWatch delivery, and up to ~15
for CloudTrail.

A rule that reports 0 signals after a successful detonation is a broken rule.
That is the whole point of the exercise.

### Negative tests

`techniques.yml` includes techniques with `proves: null` on purpose.

- `aws.persistence.iam-backdoor-user` detonates only the `CreateAccessKey` leg
  of the admin-user chain, so it should **not** match
  `cloudtrail_iam_admin_user_created`. If it does, that sequence rule is
  greedier than it looks and will be noisy in any account running Terraform.
- `aws.credential-access.secretsmanager-batch-retrieve-secrets` detonates the
  gap that `cloudtrail_secrets_mass_retrieval` documents: one
  `BatchGetSecretValue` call retrieving many secrets produces one CloudTrail
  event and slips under an event-counting threshold. If that rule stays silent
  here, the gap is confirmed real rather than theoretical.

A negative test that passes is worth as much as a positive one — it is the
difference between a rule you believe is specific and a rule you have shown is
specific.

---

## Current coverage

| Rule | Source | Proved by |
|---|---|---|
| `apache_cve_2021_41773_traversal` | apache access | real internet scanning |
| `apache_cgi_rce_attempt` | apache access | real internet scanning |
| `apache_scanner_enumeration` | apache access | real internet scanning |
| `host_sshd_password_bruteforce` | host secure | Atomic T1110.001 |
| `host_local_account_created` | host secure | Atomic T1136.001 |
| `cloudtrail_logging_disabled` | CloudTrail | Stratus cloudtrail-stop |
| `cloudtrail_iam_admin_user_created` | CloudTrail | Stratus iam-create-admin-user |
| `cloudtrail_ebs_snapshot_shared_externally` | CloudTrail | Stratus ec2-share-ebs-snapshot |
| `cloudtrail_secrets_mass_retrieval` | CloudTrail | Stratus secretsmanager-retrieve-secrets |
| `cloudtrail_enumeration_burst` | CloudTrail | Stratus (enumeration techniques) |
| `endpoint_powershell_encoded_command` | Defend `process` | encoded PowerShell on `edr-1` |

The three Apache rules need no emulation tool. The honeynet ships the real
CVE-2021-41773 build, so commodity scanners detonate it authentically within
hours of exposure — the most honest test data available.

### Known gaps

- **MySQL and Redis have no rules.** `mysql-default-creds` and `redis-no-auth`
  live on `data-01`, which is `enabled: false`. Their log groups exist (the
  platform layer creates groups for disabled hosts deliberately) but nothing
  writes to them. Worth adding when that host is turned on — the
  lateral-movement story is the best one this lab has.
- **`webapp-db` is the best uncovered target in the catalog.** It ships a MySQL
  general query log, it is `exposure: public` on 3306, and it is the backend of
  a deliberately SQL-injectable web app. Every injected statement lands in that
  log verbatim, and the ingest pipeline already groks `mysql-general`. Three
  rules are sitting there unwritten: UNION-based injection against `users`,
  `SELECT ... INTO OUTFILE` (write-to-disk, the RCE pivot), and root login from
  a non-RFC1918 address. It arrived with `vuln-app-01`, which is staged
  `enabled: false`, so nothing is missed until that host is deployed.
- **auditd is not configured.** Several Atomic techniques (T1053.003 cron,
  T1098.004 authorized_keys, T1087.001 account discovery) produce nothing on a
  stock Amazon Linux image because there is no audit watch on the relevant
  files. `/honeynet/*/host/*/audit` will stay thin until audit rules ship in
  the honeynet's user-data.
- **`BatchGetSecretValue` evades the threshold** in
  `cloudtrail_secrets_mass_retrieval` — one API call can retrieve twenty
  secrets and produce one event. Documented in the rule itself.
- **No ATT&CK coverage map.** Ten rules is not coverage; it is a start.
- **Fleet policy is code, the rest of the stack wiring is not.** `fleet/`
  covers the three package policies on `adir-aws`. The agent policy itself,
  enrollment tokens and the Elasticsearch output are still created by hand in
  `stack/`, so a rebuild needs those steps before `make fleet-apply` has an
  agent policy to attach to. `fleet-status` reports a live package policy on a
  managed agent policy that no file declares, which is the specific drift that
  went unnoticed before — but it cannot report an agent policy that does not
  exist yet.

## Why not Elastic's own detection-rules tooling

Elastic publishes a repo and CLI for exactly this. It is the right answer for
managing their rule corpus, and the wrong one here — it expects its own
repo layout and rule schema, and nothing in it knows about `catalog/*.yaml`.
The derivation that makes a rule in this repo impossible to point at a
nonexistent log group is the specific thing worth having, and it is about
eighty lines. If this grows past a few dozen rules, revisit.
