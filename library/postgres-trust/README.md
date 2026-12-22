# 🐘 PostgreSQL — Trust Auth

**Catalog service:** `postgres-trust-auth` · **Class:** misconfig · **Port:** tcp/5432 (internal)

PostgreSQL 15 with `POSTGRES_HOST_AUTH_METHOD=trust` — every connection is
authenticated as the requested role with **no password at all**. Any client that
reaches the port gets a full SQL session as the superuser. Logs every connection
and statement to stdout (picked up by the Datadog forwarder). This is the worked
example in [`docs/adding-a-service.md`](../../docs/adding-a-service.md).

**Deploy:** paste [`image.yaml`](./image.yaml) into `catalog/services.yaml`, list it
under a host, then `make validate && make honeynet-apply`.
