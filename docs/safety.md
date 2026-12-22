# Safety Model

Recovered from `9bf5788` and extended with what the lab has since taught us.
The original seven rules are unchanged — they were right.

## Rules

- Use a dedicated AWS account.
- Do not connect this lab to home, work, or production networks.
- Do not store real secrets or personal data.
- Prefer SSM Session Manager over inbound SSH.
- Scope honey credentials to synthetic resources only.
- Keep Terraform destroyable; avoid irreversible dependencies.
- Set AWS Budget alerts before deploying.

## The bait credentials are real credentials

`catalog/services.yaml` ships deliberately weak logins so the honeypots are
genuinely exploitable:

| Service | Credential |
|---|---|
| `ssh-weak-creds` | `admin` / `Password123` |
| `mysql-default-creds` | `root` / `root` |
| `redis-no-auth` | none — no `requirepass`, protected-mode off |
| `postgres-trust-auth` | none — `trust` auth, any role, no password |

These are bait and must never be reused anywhere real. An attacker who guesses
the SSH one lands a **real shell inside that container**, which is the intended
behaviour. Keep the host disposable: `make down` destroys the instance and
security group while leaving every log group and all history intact.

## Port 22 on a honeynet host is not your SSH

It is the `ssh-weak-creds` honeypot container, published deliberately on 22 so
it appears in commodity internet scanning. Do not try to administer a host
through it. There is no EC2 keypair anywhere in the Terraform — that is by
design, and SSM Session Manager is the only way in:

```bash
aws ssm start-session --target <instance-id> --region us-east-1
```

## Adversary emulation has its own blast radius

`detections/detonate/` runs real attack techniques, not simulations.

- **Stratus Red Team creates real billable AWS infrastructure** during warm-up
  and leaves it running until cleanup. Always `./stratus.sh --cleanup`, and
  check `--status` for anything still warm.
- **Stratus needs broad credentials** — far more than the read-only CloudWatch
  policy the ingest pipeline uses. Use a separate profile, and never point it
  at an account that matters. The `STRATUS_ACCOUNT_ID` guard forces you to name
  the target account explicitly before anything detonates.
- **Both tools ship destructive tests.** The runners only execute techniques
  listed in `techniques.yml`, and anything rated `destructive` additionally
  requires `ALLOW_DESTRUCTIVE=1`.

## The Elastic stack has no transport security

TLS is off end to end: `xpack.security.http.ssl.enabled=false` and the
transport equivalent. Authentication is enforced — unauthenticated requests get
401 — but the cluster password crosses the wire in a Basic auth header
protected only by WireGuard. Every service binds `0.0.0.0`, so 9200, 5601 and
8220 are reachable from any device on the tailnet.

Acceptable for a single-operator lab on a private tailnet. Not acceptable the
moment anything else joins that tailnet.

## Secrets hygiene

- `stack/.env` holds the cluster password and two Fleet tokens. It is
  gitignored and must stay that way. `stack/.env.example` documents the keys.
- Never paste credentials into a chat, an issue, or a commit message.
- **Outstanding:** a plaintext OpenRouter API key is sitting in the WSL
  `~/.bash_history` from a `sed` one-liner that wrote it into
  `redteam-agent/.env`. Rotate it at the provider and scrub the history entry.
  Still not done.
