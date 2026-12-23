# adir-stack — handover

**As of 2026-12-18.** Lives on the Windows box, in WSL Ubuntu, at `stack/` in the detection-lab repo.
Nothing here runs on the MacBook — reach it over Tailscale (see Access).

---

## Access

| What | Where |
|---|---|
| Kibana | `http://<wsl-tailnet-ip>:5601` |
| Elasticsearch | `http://<wsl-tailnet-ip>:9200` |
| SSH into the box | `ssh <user>@<wsl-tailnet-ip>` |
| Login | user `elastic`, password in `stack/.env` |

`<wsl-tailnet-ip>` is **`<wsl-node>`**, the WSL node's own Tailscale address.
It is *not* `<windows-tailnet-ip>` — that's `<windows-node>`, the Windows host
node, which has nothing listening on 5601. That mix-up was why Kibana looked
unreachable from the MacBook and the mainbox.

MagicDNS alternative: `http://<wsl-node>:5601`.

---

## State

Stack 8.17.0, single node, security on, **TLS off end to end** (fine over
Tailscale, not fine anywhere else). Basic licence, self-issued 2026-12-17.

Containers (`docker compose ps` in `stack/` in the detection-lab repo):

- `adir-es` — healthy, cluster green, 2g heap
- `adir-kibana` — healthy
- `adir-fleet-server` — healthy, `:8220`, HTTP, service-token auth
- `adir-agent` — online, enrolled into the `adir-aws` policy
- `adir-es-setup` — one-shot, exits after setting the `kibana_system` password

Fleet:

- policy `fleet-server-policy` → runs `adir-fleet-server`
- policy `adir-aws` → runs `adir-agent`, carrying three package policies:
  `aws-honeynet-cloudtrail` (exact group, dataset `aws.cloudtrail`),
  `aws-honeynet-service-logs` and `aws-honeynet-host-logs` (prefixes,
  dataset `aws.cloudwatch_logs`) — aws **2.45.2**
- policy `corp-endpoints` → every corporate endpoint, carrying
  `defend-corp-endpoints` (endpoint **8.17.1**, preset `DataCollection`,
  all protections off). `edr-1` is the Windows host.
- All four are defined in git under `detections/fleet/`; `dac fleet-status`
  compares them against the live cluster.
- Default Fleet output and Fleet server host point at
  `http://<wsl-tailnet-ip>:9200` and `:8220`. They were previously the
  docker-internal names `es:9200` and `fleet-server:8220`, which no host
  outside the compose network can resolve — an external agent could not
  enroll. On a Basic licence there is one output for **all** Fleet-managed
  agents, so this is not settable per policy.

---

## The one blocker

**No AWS credentials on the box.** `~/.aws/` holds only a `cli` cache dir — no
`credentials`, no `config`. The input starts, authenticates with nothing, and
fails:

```
Input 'aws-cloudwatch' failed with: failed to get log group names from
LogGroupNamePrefix: ... api error MissingAuthenticationTokenException
```

`~/.aws` is bind-mounted read-only into the agent at
`/usr/share/elastic-agent/.aws`, and the package policy reads profile `default`
from it. So fixing this needs no Kibana change:

```bash
aws configure            # region us-east-1
docker restart adir-agent
./verify-ingest.sh
```

**Use static access keys, not SSO.** `aws configure sso` / `aws login` write a
token cache the agent container can't refresh through a read-only mount, so the
input would keep failing. Static keys in `~/.aws/credentials` are the path that
works here.

---

## Verifying

`stack/verify-ingest.sh` — safe to re-run, prints no secrets. Checks
credentials, containers, agent health, whether AWS actually has
`/honeynet/*` log groups, input errors, doc count, which groups produced
events, and the newest event. It short-circuits with a clear message while
credentials are missing.

---

## Two things never confirmed

1. **Whether the honeynet is deployed.** Couldn't query AWS without creds.
2. **Whether `/honeynet/dev/*` log groups exist.** The prefix comes from the
   Terraform defaults in `~/GitHub/Home-Lab` (`environment = "dev"`,
   `aws_region = "us-east-1"`). If your deployed slug differs, change
   `log_group_name_prefix` on the `aws-honeynet-cloudwatch` package policy.

The honeynet's service and host logs arrive as **CloudWatch log groups**. The
CI teardown destroys the EC2 instances nightly but log groups and their history
persist, so `start_position: beginning` will backfill whatever is there.

CloudTrail is **no longer deferred** — it has its own package policy writing the
`aws.cloudtrail` dataset, which the four `cloudtrail_*` rules scope on. That
distinction matters: an agent shipping the generic `aws.cloudwatch_logs`
dataset from the same group looks perfectly healthy and fires nothing.

---

## Backups / changed files

- `stack/docker-compose.yml` — added `fleet-server` + `elastic-agent`
  (original at `docker-compose.yml.bak`)
- `stack/.env` — added `FLEET_SERVER_SERVICE_TOKEN`,
  `FLEET_ENROLLMENT_TOKEN` (original at `.env.bak`)
- `stack/verify-ingest.sh` — new
- `stack/probe.sh` — pre-existing licence probe, unchanged

If you ever wipe the `esdata` volume, the service token and enrolment token in
`.env` become invalid and both must be regenerated before Fleet comes back.

---

## Loose end

Your WSL `~/.bash_history` contains a plaintext OpenRouter API key (written
into `redteam-agent/.env` via a `sed` one-liner). Rotate it and scrub the line.

---

## Gotcha: MTU blackhole on the tailnet (found and fixed 2026-12-18)

**Symptom.** Kibana login spins forever from any remote device, while
`/api/status` responds instantly. Looks exactly like an auth problem. It isn't
— the login POST and session cookie work fine server-side.

**Cause.** WSL `eth0` was MTU **1280** while WSL `tailscale0` was *also* 1280.
WireGuard adds ~60-80 bytes of encapsulation, so full-size tunnel packets
exceeded what `eth0` could carry and were dropped with DF set. Small replies
(the 44-byte status JSON) passed; the 110 KB login page stalled forever.

**Measured.** Packets up to ~1208 bytes passed; 1228 and above were silently
dropped, against an advertised MTU of 1280.

**Fix,** applied and persisted in `/etc/wsl.conf` under the *existing* `[boot]`
section (do not add a second one — `systemd=true` already lives there):

    [boot]
    systemd=true
    command = ip link set eth0 mtu 1500

**Verify** after any WSL restart or networking change:

    cat /sys/class/net/eth0/mtu              # want 1500
    ping -c 1 -M do -s 1252 <wsl-tailnet-ip>    # want a reply, not silence

From Windows or macOS: `ping -f -l 1252 <wsl-tailnet-ip>` must reply.
If large pages hang again, check this first — before touching Kibana.

Also corrected at the same time: Kibana was advertising
`publicBaseUrl = http://localhost:5601` to every browser, which on a remote
machine points at that machine. Now driven by `KIBANA_PUBLIC_BASE_URL` in
`.env`, set to `http://<wsl-tailnet-ip>:5601`.

## Two tailnet nodes, one physical machine

- **`<wsl-node>` — <wsl-tailnet-ip>** — WSL. Runs the whole Elastic stack. sshd is
  bound to this address *only*, via `/etc/ssh/sshd_config.d/cyberlab.conf`.
- **`<windows-node>` — <windows-tailnet-ip>** — the Windows host. Runs Windows
  OpenSSH on `0.0.0.0:22`. Nothing of the stack listens here.

They are independent Tailscale peers. SSH connects straight to whichever IP you
dial; there is no jump through Windows, which is why `ssh <user>@<wsl-tailnet-ip>`
lands directly in WSL. Kibana exists on the WSL node only — hitting
`<windows-tailnet-ip>:5601` will always be refused.

---

# PICK UP HERE — next session

Everything is built and healthy. One thing is missing: AWS credentials.
Expected time to finish: a few minutes, then verification.

## Step 1 — log the CLI in

In the WSL terminal (`ssh <user>@<wsl-tailnet-ip>`, or just open Ubuntu).
The AWS CLI is v2 at `~/.local/bin/aws`, already on the login PATH.

    aws configure

Answer:

| Prompt | Value |
|---|---|
| AWS Access Key ID | your key |
| AWS Secret Access Key | your secret |
| Default region name | `us-east-1` |
| Default output format | `json` |

**Static access keys only — do not use `aws configure sso` or `aws login`.**
SSO writes a token cache that the Elastic Agent cannot refresh through its
read-only `~/.aws` mount, so the input would keep failing with the same error
and look like the wiring is broken.

The IAM user needs read-only CloudWatch Logs access. Minimal policy:

    {
      "Version": "2012-10-17",
      "Statement": [
        {
          "Sid": "DiscoverLogGroups",
          "Effect": "Allow",
          "Action": "logs:DescribeLogGroups",
          "Resource": "*"
        },
        {
          "Sid": "ReadHoneynetLogs",
          "Effect": "Allow",
          "Action": [
            "logs:DescribeLogStreams",
            "logs:GetLogEvents",
            "logs:FilterLogEvents"
          ],
          "Resource": "arn:aws:logs:us-east-1:*:log-group:/honeynet/*:*"
        }
      ]
    }

`DescribeLogGroups` cannot be scoped by prefix, hence `*` on that one. Everything
else is locked to `/honeynet/*`. No write, no delete.

## Step 2 — kick the agent and verify

    aws sts get-caller-identity          # confirm the keys work at all
    docker restart adir-agent
    stack/verify-ingest.sh

`verify-ingest.sh` checks credentials, containers, agent health, whether AWS
actually returns `/honeynet/*` log groups, input errors, document count, which
groups produced events, and the newest event. Safe to re-run, prints no secrets.

## What "done" looks like

- `verify-ingest.sh` step [4] lists one or more `/honeynet/...` log groups
- step [5] reports **0** `aws-cloudwatch` failures
- step [6] shows a non-zero document count in `logs-aws.cloudwatch_logs-default`
- step [8] prints a real event

## Known unknowns to resolve at that point

1. **Is the honeynet even deployed?** Never confirmed — there were no credentials
   to ask AWS with. The nightly CI teardown destroys EC2 instances, but log
   groups and their history persist by design, so there may be backfillable
   history even with nothing running. `start_position` is `beginning`, so it will
   pull whatever exists.
2. **Does the prefix match?** The package policy uses `/honeynet/dev/`, taken from
   the Terraform default `environment = "dev"`. If you deployed under a different
   slug, repoint `log_group_name_prefix` on the `aws-honeynet-cloudwatch` package
   policy in Kibana (Fleet > Agent policies > adir aws ingest).

## Then, the actual project

Zero detection rules exist yet. The licence probe already confirmed that basic
supports what's needed — EQL sequence rules, threshold rules with cardinality,
and the rule preview API all returned HTTP 200. Writing the first detections
against the honeynet data is the real next piece of work.

## Resume prompt

Paste this to start the next session:

> Picking up the adir-stack detection lab in WSL (`stack/` in the detection-lab repo). I've run
> `aws configure` with static read-only CloudWatch keys for us-east-1. Read
> `stack/HANDOVER.md`, then run `stack/verify-ingest.sh` and tell
> me whether the honeynet log groups are found and documents are landing in
> `logs-aws.cloudwatch_logs-default`. If the `/honeynet/dev/` prefix doesn't
> match what's actually in CloudWatch, repoint the package policy. Then let's
> write the first detection rules.
