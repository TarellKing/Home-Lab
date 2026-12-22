#!/usr/bin/env bash
set -uo pipefail
ES="-su elastic:${ELASTIC_PASSWORD} localhost:9200"
KB=(-s -u "elastic:${ELASTIC_PASSWORD}" -H 'kbn-xsrf: adir' -H 'Content-Type: application/json')
ok(){ printf '  %-34s %s\n' "$1" "$2"; }

echo "== probe =="

echo "[1] install aws integration package"
code=$(curl "${KB[@]}" -o /tmp/pkg.json -w '%{http_code}' \
  -X POST "localhost:5601/api/fleet/epm/packages/aws" -d '{"force":true}')
ok "install aws package" "HTTP $code"
ver=$(curl "${KB[@]}" "localhost:5601/api/fleet/epm/packages/aws" | jq -r '.item.version // "none"')
ok "aws package version" "$ver"

echo "[2] cloudtrail ingest pipelines registered"
curl -su "elastic:${ELASTIC_PASSWORD}" "http://localhost:9200/_ingest/pipeline/logs-aws.cloudtrail-*" | jq -r 'keys[]' | sed 's/^/  - /'

echo "[3] create an EQL sequence rule (the licence question)"
code=$(curl "${KB[@]}" -o /tmp/eql.json -w '%{http_code}' \
  -X POST "localhost:5601/api/detection_engine/rules" -d '{
  "rule_id":"adir-probe-eql-sequence",
  "name":"adir probe - eql sequence",
  "description":"Licence probe. Safe to delete.",
  "type":"eql","language":"eql","index":["logs-aws.cloudtrail-*"],
  "query":"sequence by user.name with maxspan=10m [any where true] [any where true]",
  "severity":"low","risk_score":1,"interval":"5m","from":"now-10m","enabled":false
}')
ok "create eql sequence rule" "HTTP $code"
[ "$code" != "200" ] && jq -r '.message // .error // .' /tmp/eql.json | head -5 | sed 's/^/      /'

echo "[4] create a threshold rule with cardinality"
code=$(curl "${KB[@]}" -o /tmp/thr.json -w '%{http_code}' \
  -X POST "localhost:5601/api/detection_engine/rules" -d '{
  "rule_id":"adir-probe-threshold",
  "name":"adir probe - threshold",
  "description":"Licence probe. Safe to delete.",
  "type":"threshold","language":"kuery","index":["logs-aws.cloudtrail-*"],
  "query":"*","severity":"low","risk_score":1,"interval":"5m","from":"now-10m","enabled":false,
  "threshold":{"field":["user.name"],"value":1,"cardinality":[{"field":"event.action","value":5}]}
}')
ok "create threshold rule" "HTTP $code"
[ "$code" != "200" ] && jq -r '.message // .error // .' /tmp/thr.json | head -5 | sed 's/^/      /'

echo "[5] rule preview API (drives the evaluation harness)"
code=$(curl "${KB[@]}" -o /tmp/prev.json -w '%{http_code}' \
  -X POST "localhost:5601/api/detection_engine/rules/preview" -d '{
  "name":"adir probe - preview","description":"Licence probe.",
  "type":"query","language":"kuery","index":["logs-aws.cloudtrail-*"],
  "query":"*","severity":"low","risk_score":1,"interval":"5m","from":"now-10m",
  "invocationCount":1,"timeframeEnd":"'"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"'"
}')
ok "preview rule" "HTTP $code"
jq -c '{previewId:(.previewId//null), isAborted:(.isAborted//null), logKeys:(.logs|if type=="array" then length else 0 end)}' /tmp/prev.json 2>/dev/null | sed 's/^/      /'
[ "$code" != "200" ] && jq -r '.message // .error // .' /tmp/prev.json | head -5 | sed 's/^/      /'

echo "[6] manual rule run support"
curl "${KB[@]}" "localhost:5601/api/detection_engine/rules?rule_id=adir-probe-threshold" \
  | jq -c '{id,type,enabled}' | sed 's/^/      /'

echo "[7] cleanup"
for r in adir-probe-eql-sequence adir-probe-threshold; do
  curl "${KB[@]}" -o /dev/null -X DELETE "localhost:5601/api/detection_engine/rules?rule_id=$r"
done
ok "probe rules deleted" "done"
echo "== end =="
