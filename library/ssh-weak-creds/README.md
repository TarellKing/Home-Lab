# 🔑 Weak SSH Credentials

**Catalog service:** `ssh-weak-creds` · **Class:** weak-creds · **Port:** tcp/22 (public)

OpenSSH with `PasswordAuthentication yes` and a low-entropy account
(`admin` / `Password123`). A guessed password lands a real shell **inside the
container**. Deliberately on port 22 so it shows up in commodity internet
scanning — an excellent brute-force telemetry source. No injected files; the
weakness is entirely in the container env. Keep the host disposable and never
reuse the password anywhere real.

**Deploy:** paste [`image.yaml`](./image.yaml) into `catalog/services.yaml`, list
`ssh-weak-creds` under a host, then `make validate && make honeynet-apply`.
