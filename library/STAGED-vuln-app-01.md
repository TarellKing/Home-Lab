# 🎯 Staged bundle — `vuln-app-01`

A single public box that combines four images, staged in `catalog/hosts.yaml`
with `enabled: false` (created but not deployed until you flip it on).

| Weakness | Image | Port | How to hit it |
|----------|-------|------|---------------|
| Weak SSH password | `ssh-weak-creds` | tcp/22 | `ssh admin@<ip>` / `Password123` |
| Weak DB password (public) | `webapp-db` | tcp/3306 | `mysql -h <ip> -uroot -proot123` |
| RCE | `apache-legacy` | tcp/80 | CVE-2021-41773 encoded `../` -> `/cgi-bin/` |
| SQL injection | `sqli-webapp` | tcp/8080 | `' OR '1'='1` / `UNION SELECT ... FROM users` |

The web app (`sqli-webapp`) reads from the weak database (`webapp-db`) over the
docker0 gateway `172.17.0.1:3306`, so a UNION injection against the app dumps the
same database an attacker could also brute-force directly on 3306.

## Deploy it

```bash
# 1. flip enabled: false -> true for vuln-app-01 in catalog/hosts.yaml
# 2. create its log groups + rebuild the fleet
make validate
make platform-apply     # webapp-db general/error log groups
make honeynet-apply     # stands up the box (~2 min)
make status             # prints the public IP
```

## Tear it back down

Flip `enabled` back to `false` and `make honeynet-apply`, or `make down` to drop
the whole disposable layer. Log groups (and history) survive either way.

> ⚠️ This box is deliberately, thoroughly vulnerable and fully internet-facing.
> Run it only in the dedicated throwaway account. Never reuse any of its
> passwords anywhere real.
