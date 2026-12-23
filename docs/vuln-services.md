# Vulnerable Services

What this lab can run, and what each weakness actually gives an attacker.

> **`catalog/services.yaml` and `catalog/hosts.yaml` are authoritative.** They are
> what Terraform reads and what `detections/lib/catalog.py` derives log-group
> names from. This page is the prose: why each service is vulnerable and how to
> exploit it. It deliberately does not restate the config, because a second copy
> of the config is a copy that goes stale — which is exactly what happened to the
> `library/` directory this page replaces.

| Service | Class | Port (exposure) | What an attacker gets | Staged on |
|---|---|---|---|---|
| `apache-legacy` | cve | 80/tcp (public) | Unauthenticated **RCE** via encoded path traversal | edge-01, vuln-app-01 |
| `ssh-weak-creds` | weak-creds | 2222/tcp (public) | Guessable password, then a shell inside the container | edge-01, vuln-app-01 |
| `mysql-default-creds` | weak-creds | 3306/tcp (internal) | `root`/`root`, but only after a lateral pivot | data-01 |
| `redis-no-auth` | misconfig | 6379/tcp (internal) | No auth: key read/write and cron-write persistence | data-01 |
| `postgres-trust-auth` | misconfig | 5432/tcp (internal) | A passwordless superuser SQL session | data-01 |
| `webapp-db` | weak-creds | 3306/tcp (public) | Weak root password, exposed straight to the internet | vuln-app-01 |
| `sqli-webapp` | injection | 80/tcp (public) | Auth bypass and a DB dump via **SQL injection** | vuln-app-01 |

The table above is generated from the catalog. If you change a port or a
weakness class, change it in the catalog and regenerate, not here.

---

## apache-legacy — CVE-2021-41773, unauthenticated RCE

Apache httpd **2.4.49** with a permissive `httpd.conf` that enables `cgi-bin` and
relaxes the directory policy. An encoded `../` traversal against the aliased
directory becomes remote code execution as the httpd user. This is the image
running on `edge-01`, and it is genuinely exploitable — verified end to end.

It needs no emulation tool to test. Ship it to the internet and commodity
scanners detonate it authentically within hours, which makes it the most honest
test data in the lab. Three of the detection rules were proved this way.

Config in `services/apache-legacy/`: `httpd.conf` (the permissive config that
turns traversal into RCE) and `index.html` (a decoy landing page).

## sqli-webapp — textbook SQL injection

A PHP "customer login" page that interpolates username and password straight
into a SQL query. It reaches `webapp-db` over the docker0 gateway
(`172.17.0.1`) on its published port, so no shared compose network is needed.
`mysqli` is installed at container start, so this stays a stock
`php:8.2-apache` image plus one injected file — no image build.

```
username:  ' OR '1'='1                                        -> auth bypass
username:  ' UNION SELECT id,username,password FROM users --  -> dumps webapp-db
```

Config in `services/sqli-webapp/`: `index.php`, deliberately vulnerable.
Pairs with `webapp-db`, its weak-credential backend.

## webapp-db — weak root password, internet-facing

MySQL 5.7 with root password `root123` exposed directly to the internet, and the
backend `sqli-webapp` queries. The general query log is on, so every statement is
captured verbatim — both direct brute-force attempts and the injection payloads
relayed by the web app.

Config in `services/webapp-db/`: `my.cnf` (enables the general and error logs)
and `seed.sql` (creates the `users` table with plaintext bait credentials).

## ssh-weak-creds — guessable password

OpenSSH with `PasswordAuthentication yes` and a low-entropy account
(`admin` / `Password123`). A guessed password lands a real shell inside the
container. Deliberately on port 22 so it appears in commodity internet scanning,
which makes it a good brute-force telemetry source. No injected files; the
weakness is entirely in the container environment.

Keep its host disposable and never reuse that password anywhere real.

## mysql-default-creds — `root`/`root`, internal only

MySQL 5.7 with default credentials, exposed **internal-only**. An attacker has to
pivot from the edge tier to reach it, which is the lateral-movement story worth
detecting. The general query log is on, so every statement is captured.

Config in `services/mysql-default-creds/`: `my.cnf`.

For an internet-facing weak MySQL, use `webapp-db` instead.

## redis-no-auth — no auth, bound to everything

Redis 6 with no `requirepass` and `protected-mode off` — the classic
"bound to 0.0.0.0, no auth" mistake. An attacker can read and write keys, and
will usually try the `CONFIG SET dir` cron-write persistence trick.

Config in `services/redis-no-auth/`: `redis.conf`.

## postgres-trust-auth — passwordless superuser

PostgreSQL 15 with `POSTGRES_HOST_AUTH_METHOD=trust`. Every connection is
authenticated as the requested role with no password at all, so any client that
reaches the port gets a superuser session.

It logs connections and statements to **stdout**, which is the catch: see the
warning below. This is the worked example in
[`adding-a-service.md`](adding-a-service.md).

---

## The stdout trap

`ssh-weak-creds`, `postgres-trust-auth` and `sqli-webapp` declare `logs: []`.
Their output goes to container stdout, and **nothing currently collects it.**

The Datadog agent (`container_collect_all`) was meant to be that forwarder, and
it is still wired into `terraform/layers/honeynet/compute.tf` with
`datadog_enabled` defaulting to `true`. With Elastic as the SIEM, that forwarder
is not in the path, so a detection rule written against any of those three
services can never fire. `make detections-validate` warns about exactly this.

Either give those services file-based logs and a CloudWatch log group, or accept
that they are attack surface without telemetry — but do not write rules against
them expecting results.

---

## Staged bundle: `vuln-app-01`

One public box combining four images, staged in `catalog/hosts.yaml` with
`enabled: false` — created but not deployed until you flip it on.

| Weakness | Service | How to hit it |
|---|---|---|
| Weak SSH password | `ssh-weak-creds` | `ssh admin@<ip>` / `Password123` |
| Weak public DB password | `webapp-db` | `mysql -h <ip> -uroot -proot123` |
| RCE | `apache-legacy` | CVE-2021-41773 encoded `../` into `/cgi-bin/` |
| SQL injection | `sqli-webapp` | `' OR '1'='1`, or `UNION SELECT ... FROM users` |

The web app reads from the weak database over `172.17.0.1:3306`, so a UNION
injection against the app dumps the same data an attacker could also brute-force
directly on 3306. That overlap is the point: two very different attack paths
landing on one dataset, which is what makes it worth correlating.

```bash
# 1. flip enabled: false -> true for vuln-app-01 in catalog/hosts.yaml
make validate
make platform-apply     # creates webapp-db's log groups
make honeynet-apply     # stands the box up (~2 min)
make status             # prints the public IP
```

Tear down by flipping `enabled` back to `false` and re-applying, or `make down`
to drop the whole disposable layer. Log groups and their history survive either.

> This box is deliberately and thoroughly vulnerable, and fully internet-facing.
> Run it only in the dedicated throwaway account, and never reuse any of its
> passwords anywhere real.

---

## Adding or duplicating a service

```bash
./scripts/new-service.sh <new-name>          # scaffolds services/<new-name>/
cp services/<source>/* services/<new-name>/  # if cloning an existing one
```

Then add the service under `services:` in `catalog/services.yaml`, list it under
a host in `catalog/hosts.yaml`, change any colliding host ports, and
`make validate`. See [`adding-a-service.md`](adding-a-service.md) for the worked
example.
