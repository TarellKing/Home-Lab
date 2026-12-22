# 🔥 Apache Vuln — CVE-2021-41773 (RCE)

**Catalog service:** `apache-legacy` · **Class:** cve · **Port:** tcp/80 (public)

Apache httpd **2.4.49** with a permissive `httpd.conf` that enables `cgi-bin`
and relaxes the directory policy. An encoded `../` path traversal against the
aliased directory becomes **unauthenticated remote code execution** as the httpd
user. This is the image already running on `edge-01` — genuinely exploitable,
verified end to end.

**Injection files (in `services/apache-legacy/`):**
- `httpd.conf` — the permissive config that turns traversal into RCE
- `index.html` — the decoy landing page

**Deploy it:** copy the stub in [`image.yaml`](./image.yaml) into
`catalog/services.yaml`, add `apache-legacy` under a host in `catalog/hosts.yaml`,
then `make validate && make honeynet-apply`.

**Duplicate it** (stamp a renamed copy):
```bash
./scripts/new-service.sh apache-rce-2         # scaffolds services/apache-rce-2/
cp services/apache-legacy/* services/apache-rce-2/
# paste image.yaml into catalog/services.yaml, rename the key + config_dir to apache-rce-2
```
