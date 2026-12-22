# Stack

The Elastic stack that consumes the honeynet's telemetry: Elasticsearch,
Kibana, Fleet Server and one Elastic Agent, all in Docker Compose.

This used to live outside the repo at `~/adir-stack`, which meant the SIEM half
of the project had no version control at all. It is here now so one repo holds
the infrastructure that produces telemetry, the rules that detect on it, and
the stack that stores it.

## Running it

```bash
cd stack
cp .env.example .env        # then fill it in -- see the comments in that file
docker compose up -d
```

The compose file pins `name: adir` on its first line, so the Compose project
and its `adir_esdata` volume are **not** tied to this directory. That is what
made moving it into the repo safe, and it means you can move it again without
orphaning your indices.

| | |
|---|---|
| Kibana | `http://<tailnet-ip>:5601` |
| Elasticsearch | `http://<tailnet-ip>:9200` |
| Fleet Server | `http://<tailnet-ip>:8220` |
| Credentials | `.env` (gitignored) |

## Files

| File | What it is |
|---|---|
| `docker-compose.yml` | the stack |
| `.env.example` | required keys, documented; copy to `.env` |
| `probe.sh` | licence capability probe — what this basic licence actually allows |
| `probe-output.txt` | recorded output of the above, so the answer is kept |
| `verify-ingest.sh` | end-to-end ingest check, from credentials to documents |
| `HANDOVER.md` | operational runbook and current blockers |

## Using it with the detections

The detection tooling reads credentials from the environment, so source this
stack's `.env` before running it:

```bash
set -a; . stack/.env; set +a
export KIBANA_URL=http://localhost:5601
export ELASTICSEARCH_URL=http://localhost:9200

make detections-validate
make detections-deploy
```

See [`../detections/README.md`](../detections/README.md).

## Two things that will bite you

**TLS is off end to end.** `xpack.security.http.ssl.enabled=false` and the
transport equivalent. Authentication *is* enforced — an unauthenticated request
to Elasticsearch or the Fleet API returns 401 — but the password crosses the
wire in a Basic auth header protected only by WireGuard. Every service binds
`0.0.0.0`, so anything on the tailnet can reach 9200, 5601 and 8220.

**`KIBANA_PUBLIC_BASE_URL` must match how you actually reach Kibana.** Kibana
injects it into page metadata. Point it at `localhost` and the login page will
load for a browser on the same host and hang half-rendered for every other
machine, which looks exactly like an authentication failure and is not one.
