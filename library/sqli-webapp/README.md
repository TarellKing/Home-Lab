# 💉 SQL Injection Web App

**Catalog service:** `sqli-webapp` · **Class:** injection · **Port:** tcp/8080 (public)

A PHP "customer login" page that interpolates the username/password straight
into a SQL query — a textbook SQL injection. It talks to **`webapp-db`** over the
docker0 gateway (`172.17.0.1`) on its published port, so no shared compose
network is needed. `mysqli` is installed at container start, so this stays a
stock `php:8.2-apache` image plus one injected file — **no image build**.

Try it once deployed:
```
username:  ' OR '1'='1                                              -> auth bypass
username:  ' UNION SELECT id,username,password FROM users --        -> dumps webapp-db
```

**Injection file (in `services/sqli-webapp/`):** `index.php` (deliberately vulnerable).
**Pairs with:** the `webapp-db` image (its weak-cred backend).

**Deploy:** paste [`image.yaml`](./image.yaml) into `catalog/services.yaml`, list
`sqli-webapp` (and `webapp-db`) under a host, then `make validate && make honeynet-apply`.
