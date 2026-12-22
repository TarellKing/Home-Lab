# 📦 Redis — No Auth

**Catalog service:** `redis-no-auth` · **Class:** misconfig · **Port:** tcp/6379 (internal)

Redis 6 with no `requirepass` and `protected-mode off` — the classic "bound to
0.0.0.0, no auth" mistake. Attackers can read/write keys and will usually try the
`CONFIG SET dir` + cron-write persistence trick.

**Injection file (in `services/redis-no-auth/`):** `redis.conf`.

**Deploy:** paste [`image.yaml`](./image.yaml) into `catalog/services.yaml`, list it
under a host, then `make validate && make platform-apply && make honeynet-apply`.
