# 🗄️ MySQL Default Creds (internal)

**Catalog service:** `mysql-default-creds` · **Class:** weak-creds · **Port:** tcp/3306 (internal)

MySQL 5.7 with default `root/root` credentials, exposed **internal-only** — an
attacker has to pivot from the edge tier to reach it, which is exactly the
lateral-movement story you want to detect. The general query log is on, so every
statement is captured verbatim.

**Injection file (in `services/mysql-default-creds/`):** `my.cnf` (turns on the query log).

> For an internet-facing weak MySQL, see the [`webapp-db`](../webapp-db/) image instead.

**Deploy:** paste [`image.yaml`](./image.yaml) into `catalog/services.yaml`, list it
under a host, then `make validate && make platform-apply && make honeynet-apply`.
