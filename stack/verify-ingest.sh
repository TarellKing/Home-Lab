#!/usr/bin/env bash
# Verify the honeynet CloudWatch -> Elastic ingest path end to end.
# Safe to re-run. Reads nothing it shouldn't; prints no secrets.
set -uo pipefail
# Resolve this script's own directory, so the stack can be moved without
# breaking it (it used to hardcode ~/adir-stack).
cd "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
set -a; . ./.env; set +a

ES="http://localhost:9200"
KBU="http://localhost:5601"
EU="elastic:${ELASTIC_PASSWORD}"
KB=(-s -u "$EU" -H 'kbn-xsrf: adir' -H 'Content-Type: application/json')
ok(){ printf '  %-38s %s\n' "$1" "$2"; }

echo "== verify ingest =="

echo "[1] credentials"
if [ -f /home/kingt/.aws/credentials ]; then
  ok "~/.aws/credentials" "present"
  ok "profiles" "$(grep -oE '^\[[^]]+\]' /home/kingt/.aws/credentials | tr -d '[]' | paste -sd, -)"
else
  ok "~/.aws/credentials" "MISSING -- run: aws configure"
  echo "   nothing downstream can work yet; stopping."
  echo "== end =="
  exit 0
fi
ok "region (policy)" "us-east-1"

echo "[2] containers"
docker compose ps --format '{{.Name}} {{.Status}}' | sed 's/^/  /'

echo "[3] fleet agents"
curl "${KB[@]}" "$KBU/api/fleet/agents?perPage=50&showInactive=false" | python3 -c "
import sys,json
d=json.load(sys.stdin)
print('  active:', d.get('total'))
for a in d.get('items',[]):
    print(f\"    {a.get('id')[:8]} policy={a.get('policy_id')} status={a.get('status')}\")
    for c in (a.get('components') or []):
        print(f\"        {c.get('id')}: {c.get('status')} {str(c.get('message'))[:70]}\")
"

echo "[4] does AWS see the honeynet log groups?"
if command -v aws >/dev/null; then
  aws logs describe-log-groups --log-group-name-prefix /honeynet/ --region us-east-1 \
    --query 'logGroups[].[logGroupName,storedBytes]' --output text 2>&1 | head -25 | sed 's/^/  /'
else
  echo "  aws cli not installed on host; skipping"
fi

echo "[5] agent input errors since last restart"
ERRS=$(docker logs --since 15m adir-agent 2>&1 | grep -c "Input 'aws-cloudwatch' failed")
ok "aws-cloudwatch failures (15m)" "$ERRS"
if [ "$ERRS" -gt 0 ]; then
  docker logs --since 15m adir-agent 2>&1 | grep "Input 'aws-cloudwatch' failed" | tail -2 \
    | grep -oE 'api error [A-Za-z]+|failed to [a-z ]+' | sed 's/^/      /'
fi

echo "[6] documents landed"
curl -s -u "$EU" "$ES/logs-aws.cloudwatch_logs-default/_count" \
  | python3 -c "import sys,json; print('  doc count:', json.load(sys.stdin).get('count','(index not created yet)'))" 2>/dev/null \
  || echo "  doc count: (index not created yet)"

echo "[7] which log groups actually produced events"
curl -s -u "$EU" -H 'Content-Type: application/json' \
  "$ES/logs-aws.cloudwatch_logs-default/_search" -d '{
  "size":0,
  "aggs":{"groups":{"terms":{"field":"aws.cloudwatch.log_group","size":20}}}
}' | python3 -c "
import sys,json
try:
    d=json.load(sys.stdin)
    b=d.get('aggregations',{}).get('groups',{}).get('buckets',[])
    if not b: print('  (no events yet)')
    for x in b: print(f\"  {x['key']}  {x['doc_count']}\")
except Exception: print('  (no data)')
" 2>/dev/null

echo "[8] newest event"
curl -s -u "$EU" -H 'Content-Type: application/json' \
  "$ES/logs-aws.cloudwatch_logs-default/_search" -d '{
  "size":1,"sort":[{"@timestamp":"desc"}],
  "_source":["@timestamp","aws.cloudwatch.log_group","aws.cloudwatch.log_stream","message"]
}' | python3 -c "
import sys,json
try:
    h=json.load(sys.stdin)['hits']['hits']
    if not h: print('  (none)')
    else:
        s=h[0]['_source']
        print('  @timestamp:', s.get('@timestamp'))
        print('  group    :', s.get('aws',{}).get('cloudwatch',{}).get('log_group'))
        print('  message  :', str(s.get('message'))[:160])
except Exception: print('  (none)')
" 2>/dev/null

echo "== end =="
