# 🖼️ Image Library — available honeypots

A browsable menu of the honeypot "images" this lab can run. Each folder is one
image: a short card (`README.md`) plus a paste-ready catalog stub (`image.yaml`)
you drop into `catalog/services.yaml` to deploy or duplicate it.

> This folder is the **menu of what you _can_ run**. What is **actually wired up
> and deployed** lives in `catalog/services.yaml` + `catalog/hosts.yaml`, and the
> weakness-injecting config files live in `services/<name>/`. The `image.yaml`
> stubs here mirror those catalog entries and point at the same `services/` files.

| Image | Label | Class | Port (exposure) | What an attacker gets |
|-------|-------|-------|-----------------|-----------------------|
| [`apache-vuln`](./apache-vuln/) | Apache Vuln (CVE-2021-41773) | cve | 80 (public) | Unauthenticated **RCE** via path traversal |
| [`sqli-webapp`](./sqli-webapp/) | SQL Injection Web App | injection | 8080 (public) | Auth bypass + DB dump via **SQL injection** |
| [`webapp-db`](./webapp-db/) | Weak-Cred MySQL (public) | weak-creds | 3306 (public) | Weak root password, internet-exposed |
| [`ssh-weak-creds`](./ssh-weak-creds/) | Weak SSH Credentials | weak-creds | 22 (public) | Guessable password -> shell in container |
| [`mysql-default-creds`](./mysql-default-creds/) | MySQL Default Creds | weak-creds | 3306 (internal) | root/root after a lateral pivot |
| [`redis-no-auth`](./redis-no-auth/) | Redis No Auth | misconfig | 6379 (internal) | No auth -> key R/W, cron-write persistence |
| [`postgres-trust`](./postgres-trust/) | PostgreSQL Trust Auth | misconfig | 5432 (internal) | Passwordless superuser session |

## Deploy an image

1. Copy the block from the image's `image.yaml` into `catalog/services.yaml` (under `services:`).
2. Add the service name under a host in `catalog/hosts.yaml`.
3. `make validate && make platform-apply && make honeynet-apply`.

## Duplicate an image (stamp a renamed copy)

```bash
./scripts/new-service.sh <new-name>        # scaffolds services/<new-name>/
cp services/<source>/* services/<new-name>/ 2>/dev/null || true
# paste the image.yaml block, rename the service key + config_dir to <new-name>,
# and change any colliding host ports.
make validate
```

## Ready-made bundle

**`vuln-app-01`** (staged in `catalog/hosts.yaml`, `enabled: false`) bundles four
images on one public box — weak SSH, weak public MySQL, Apache RCE, and the
SQL-injection web app. See [`STAGED-vuln-app-01.md`](./STAGED-vuln-app-01.md).
