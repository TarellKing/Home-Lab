#!/usr/bin/env bash
# =============================================================================
# Prerequisite check.
# =============================================================================
# Recovered from 9bf5788 and extended. The original checked terraform, aws and
# make. It was dropped in the August restructure, and on 2026-12-21 a deploy
# failed because terraform was not installed -- exactly what this would have
# caught. Hence the extension to cover the detection tooling and the stack.
#
#   ./scripts/check-prereqs.sh
# =============================================================================
set -uo pipefail

FAIL=0
ok()   { printf '  \033[32mok\033[0m    %-22s %s\n' "$1" "$2"; }
bad()  { printf '  \033[31mMISSING\033[0m %-19s %s\n' "$1" "$2"; FAIL=1; }
warn() { printf '  \033[33mwarn\033[0m  %-22s %s\n' "$1" "$2"; }

need() {
  local bin="$1" why="$2"
  if command -v "$bin" >/dev/null 2>&1; then
    ok "$bin" "$(command -v "$bin")"
  else
    bad "$bin" "$why"
  fi
}

optional() {
  local bin="$1" why="$2"
  if command -v "$bin" >/dev/null 2>&1; then
    ok "$bin" "$(command -v "$bin")"
  else
    warn "$bin" "$why"
  fi
}

echo "=== deploy toolchain ==="
need terraform "required to apply any layer"
need aws       "required for every AWS call and for SSM access"
need make      "the documented entry point for every workflow"

echo
echo "=== detection tooling ==="
need python3 "runs detections/dac.py"
need jq      "used by the detonation runners"
python3 -c 'import yaml'     2>/dev/null && ok "python:pyyaml"  "present" \
  || bad "python:pyyaml"  "pip install pyyaml"
python3 -c 'import requests' 2>/dev/null && ok "python:requests" "present" \
  || bad "python:requests" "pip install requests"

echo
echo "=== stack ==="
need docker "runs the Elastic stack in stack/"
if docker compose version >/dev/null 2>&1; then
  ok "docker compose" "$(docker compose version --short 2>/dev/null)"
else
  bad "docker compose" "the v2 plugin, not docker-compose"
fi

echo
echo "=== adversary emulation (optional) ==="
optional stratus "detections/detonate/stratus.sh --install"

echo
echo "=== versions ==="
command -v terraform >/dev/null 2>&1 && terraform version | head -1 | sed 's/^/  /'
command -v aws       >/dev/null 2>&1 && aws --version 2>&1 | sed 's/^/  /'
command -v python3   >/dev/null 2>&1 && python3 --version | sed 's/^/  /'

echo
echo "=== duplicate terraform installs ==="
# Having two on PATH is how you end up applying with one version and
# validating with another.
mapfile -t tfs < <(type -a terraform 2>/dev/null | awk '{print $NF}' | sort -u)
if [ "${#tfs[@]}" -gt 1 ]; then
  warn "terraform" "${#tfs[@]} installs on PATH:"
  printf '           %s\n' "${tfs[@]}"
else
  ok "terraform" "single install"
fi

echo
echo "=== AWS credentials ==="
if aws sts get-caller-identity >/dev/null 2>&1; then
  ok "credentials" "account $(aws sts get-caller-identity --query Account --output text)"
  ok "region"      "${AWS_REGION:-$(aws configure get region 2>/dev/null || echo 'unset')}"
else
  bad "credentials" "no usable credentials -- run: aws configure"
  echo "           Nothing can be deployed and no telemetry can flow until"
  echo "           this is resolved. See docs/roadmap.md."
fi

echo
echo "=== stack .env ==="
if [ -f stack/.env ]; then
  missing=""
  for key in STACK_VERSION ELASTIC_PASSWORD KIBANA_PASSWORD \
             KIBANA_ENCRYPTION_KEY FLEET_SERVER_SERVICE_TOKEN \
             FLEET_ENROLLMENT_TOKEN KIBANA_PUBLIC_BASE_URL; do
    grep -qE "^${key}=.+" stack/.env 2>/dev/null || missing="$missing $key"
  done
  if [ -n "$missing" ]; then
    warn "stack/.env" "present but empty/absent keys:$missing"
  else
    ok "stack/.env" "all required keys set"
  fi
else
  warn "stack/.env" "absent -- cp stack/.env.example stack/.env"
fi

echo
if [ "$FAIL" -eq 0 ]; then
  echo "all required prerequisites present."
else
  echo "one or more required prerequisites are missing (see MISSING above)."
fi
exit "$FAIL"
