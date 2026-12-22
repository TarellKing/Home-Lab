# 🗝️ Weak-Cred MySQL (public)

**Catalog service:** `webapp-db` · **Class:** weak-creds · **Port:** tcp/3306 (public)

MySQL 5.7 with a **weak root password (`root123`)** exposed straight to the
internet, and the backend the `sqli-webapp` queries. The general query log is on,
so every statement — direct brute-force attempts *and* the SQL-injection payloads
relayed by the web app — is captured verbatim to a file that ships to CloudWatch
and Datadog.

**Injection files (in `services/webapp-db/`):**
- `my.cnf` — turns on the general/error query logs
- `seed.sql` — creates the `users` table with plaintext bait credentials

**Deploy:** paste [`image.yaml`](./image.yaml) into `catalog/services.yaml`, list
`webapp-db` under a host, then `make validate && make platform-apply && make honeynet-apply`
(platform-apply creates its log groups).
