#!/usr/bin/env bash
# =============================================================================
# Atomic Red Team runner -- executes host techniques ON the honeynet instance.
# =============================================================================
# Access is via SSM Session Manager because the honeynet has no EC2 keypair by
# design (there is no `key_name` anywhere in the Terraform). Port 22 on that
# host is the ssh-weak-creds honeypot container, not host SSH -- do not try to
# log in there.
#
#   ./atomic.sh --list
#   ./atomic.sh --bootstrap              install pwsh + Invoke-AtomicRedTeam
#   ./atomic.sh T1136.001                detonate
#   ./atomic.sh --cleanup T1136.001      run the atomic's own cleanup
#
# Only techniques listed in techniques.yml run. Destructive ones additionally
# require ALLOW_DESTRUCTIVE=1.
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
CATALOGUE="$HERE/techniques.yml"
HONEYNET="$REPO/terraform/layers/honeynet"

export PATH="$HOME/.local/bin:$PATH"
AWS_REGION="${AWS_REGION:-us-east-1}"

die() { echo "error: $*" >&2; exit 1; }
note() { echo "  $*"; }

# -- catalogue ---------------------------------------------------------------
tech_field() {
  python3 - "$CATALOGUE" "$1" "$2" <<'PY'
import sys, yaml
cat, tech, field = sys.argv[1], sys.argv[2], sys.argv[3]
with open(cat) as fh:
    data = yaml.safe_load(fh)
entry = (data.get("atomic_red_team", {}).get("techniques") or {}).get(tech)
if entry is None:
    sys.exit(3)
value = entry.get(field)
print("" if value is None else value)
PY
}

cmd_list() {
  python3 - "$CATALOGUE" <<'PY'
import sys, yaml
with open(sys.argv[1]) as fh:
    data = yaml.safe_load(fh)
art = data.get("atomic_red_team", {})
print(f"target host: {art.get('target')}")
print()
print(f"{'TECHNIQUE':<12} {'SAFETY':<12} {'PROVES':<34} NAME")
for tid, e in (art.get("techniques") or {}).items():
    proves = e.get("proves") or "-- no rule yet --"
    print(f"{tid:<12} {e.get('safety',''):<12} {proves:<34} {e.get('name','')}")
PY
}

# -- instance ----------------------------------------------------------------
resolve_instance() {
  local target
  target="$(python3 -c "
import yaml
print(yaml.safe_load(open('$CATALOGUE'))['atomic_red_team']['target'])")"

  local json
  json="$(terraform -chdir="$HONEYNET" output -json instances 2>/dev/null)" \
    || die "cannot read honeynet outputs. Has the layer been applied? \
Run: make honeynet-init && make honeynet-apply"

  local id
  id="$(printf '%s' "$json" | jq -r --arg h "$target" '.[$h].instance_id // empty')"
  [ -n "$id" ] || die "host '$target' not found in honeynet outputs. \
Is it enabled in catalog/hosts.yaml?"
  printf '%s' "$id"
}

send_command() {
  local instance="$1"; shift
  local description="$1"; shift
  local script="$1"

  local cmd_id
  cmd_id="$(aws ssm send-command \
    --region "$AWS_REGION" \
    --instance-ids "$instance" \
    --document-name AWS-RunShellScript \
    --comment "$description" \
    --parameters "commands=[$(printf '%s' "$script" | jq -Rs .)]" \
    --query 'Command.CommandId' --output text)" \
    || die "ssm send-command failed. Check the instance has the SSM agent \
running and the AmazonSSMManagedInstanceCore policy attached."

  note "command id: $cmd_id"
  note "waiting for completion..."

  aws ssm wait command-executed \
    --region "$AWS_REGION" \
    --command-id "$cmd_id" \
    --instance-id "$instance" 2>/dev/null || true

  aws ssm get-command-invocation \
    --region "$AWS_REGION" \
    --command-id "$cmd_id" \
    --instance-id "$instance" \
    --query '{status:Status,stdout:StandardOutputContent,stderr:StandardErrorContent}' \
    --output json | python3 -c "
import json, sys
r = json.load(sys.stdin)
print(f\"  status: {r['status']}\")
if r.get('stdout'): print('  --- stdout ---'); print(r['stdout'])
if r.get('stderr'): print('  --- stderr ---'); print(r['stderr'])
"
}

# -- bootstrap ---------------------------------------------------------------
cmd_bootstrap() {
  local instance; instance="$(resolve_instance)"
  echo "== bootstrapping Atomic Red Team on $instance =="

  send_command "$instance" "install Invoke-AtomicRedTeam" '
set -e
if command -v pwsh >/dev/null 2>&1 && [ -d /opt/atomic-red-team ]; then
  echo "already bootstrapped: $(pwsh --version)"
  exit 0
fi
# PowerShell 7 is the supported harness for Invoke-AtomicRedTeam.
curl -fsSL -o /tmp/pwsh.rpm https://github.com/PowerShell/PowerShell/releases/latest/download/powershell-7.4.6-1.rh.x86_64.rpm 2>/dev/null \
  || dnf install -y -q powershell 2>/dev/null \
  || { echo "could not install powershell"; exit 1; }
[ -f /tmp/pwsh.rpm ] && dnf install -y -q /tmp/pwsh.rpm || true
mkdir -p /opt/atomic-red-team
pwsh -NoProfile -Command "
  Install-Module -Name invoke-atomicredteam -Scope AllUsers -Force -AllowClobber
  Install-AtomicRedTeam -InstallPath /opt/atomic-red-team -Force
"
echo "bootstrapped: $(pwsh --version)"
'
}

# -- detonate ----------------------------------------------------------------
run_technique() {
  local technique="$1"
  local mode="$2"   # detonate | cleanup

  local safety proves name
  safety="$(tech_field "$technique" safety)" \
    || die "technique '$technique' is not in techniques.yml. \
Run --list to see what is approved."
  proves="$(tech_field "$technique" proves)"
  name="$(tech_field "$technique" name)"

  if [ "$safety" = "destructive" ] && [ "${ALLOW_DESTRUCTIVE:-0}" != "1" ]; then
    die "'$technique' is marked destructive. \
Re-run with ALLOW_DESTRUCTIVE=1 if you mean it."
  fi

  local instance; instance="$(resolve_instance)"
  echo "== $mode $technique -- $name =="
  note "safety:   $safety"
  note "proves:   ${proves:-'(no rule yet)'}"
  note "instance: $instance"
  echo

  local flag=""
  [ "$mode" = "cleanup" ] && flag="-Cleanup"

  send_command "$instance" "atomic $mode $technique" "
set -e
command -v pwsh >/dev/null 2>&1 || { echo 'not bootstrapped -- run ./atomic.sh --bootstrap'; exit 1; }
pwsh -NoProfile -Command \"
  Import-Module invoke-atomicredteam -Force
  \\\$PSDefaultParameterValues = @{'Invoke-AtomicTest:PathToAtomicsFolder'='/opt/atomic-red-team/atomics'}
  Invoke-AtomicTest $technique $flag -Confirm:\\\$false
\"
"

  if [ "$mode" = "detonate" ] && [ -n "$proves" ]; then
    echo
    note "telemetry takes up to ~2 min to reach CloudWatch, plus the"
    note "integration's poll interval. Then verify with:"
    note "    python3 detections/dac.py preview $proves"
  fi
}

# -- main --------------------------------------------------------------------
[ -f "$CATALOGUE" ] || die "missing $CATALOGUE"
command -v jq >/dev/null 2>&1 || die "jq is required"
command -v aws >/dev/null 2>&1 || die "aws cli is required"

case "${1:-}" in
  --list|"")        cmd_list ;;
  --bootstrap)      cmd_bootstrap ;;
  --cleanup)        [ $# -ge 2 ] || die "--cleanup needs a technique"
                    run_technique "$2" cleanup ;;
  -h|--help)        sed -n '2,20p' "${BASH_SOURCE[0]}" ;;
  *)                run_technique "$1" detonate ;;
esac
