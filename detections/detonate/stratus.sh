#!/usr/bin/env bash
# =============================================================================
# Stratus Red Team runner -- AWS control-plane techniques, detected in
# CloudTrail.
# =============================================================================
# Stratus detonates REAL attack techniques against a REAL AWS account. It warms
# up actual infrastructure first (IAM users, EBS volumes, secrets), so:
#
#   * it costs real money while warm -- always clean up
#   * it needs credentials well beyond the read-only CloudWatch policy this
#     lab otherwise uses
#   * it must never be pointed at an account that matters
#
# The account guard below exists for that last reason. Set
# STRATUS_ACCOUNT_ID to the account you intend to detonate in, and the runner
# refuses to proceed if the caller identity does not match.
#
#   ./stratus.sh --install
#   ./stratus.sh --list
#   ./stratus.sh aws.persistence.iam-create-admin-user
#   ./stratus.sh --status                  what is still warm (and billing)
#   ./stratus.sh --cleanup <technique>
#   ./stratus.sh --cleanup-all
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CATALOGUE="$HERE/techniques.yml"
BIN="${STRATUS_BIN:-$HOME/.local/bin/stratus}"

export PATH="$HOME/.local/bin:$PATH"
export AWS_REGION="${AWS_REGION:-us-east-1}"

die() { echo "error: $*" >&2; exit 1; }
note() { echo "  $*"; }

# -- install -----------------------------------------------------------------
cmd_install() {
  if [ -x "$BIN" ]; then
    echo "already installed: $("$BIN" version 2>/dev/null || echo "$BIN")"
    return 0
  fi

  local work; work="$(mktemp -d)"; trap 'rm -rf "$work"' RETURN
  cd "$work"

  local tag
  tag="$(curl -fsSL https://api.github.com/repos/DataDog/stratus-red-team/releases/latest \
         | jq -r '.tag_name')"
  [ -n "$tag" ] && [ "$tag" != "null" ] || die "could not resolve latest release"
  echo "latest stratus-red-team: $tag"

  # Release assets are named by OS and raw `uname -m` arch, not by version.
  local arch
  case "$(uname -m)" in
    x86_64|amd64) arch="x86_64" ;;
    aarch64|arm64) arch="arm64" ;;
    i386|i686) arch="i386" ;;
    *) die "unsupported architecture: $(uname -m)" ;;
  esac

  # The OS half matters too: this repo is driven from both a Linux box and a
  # macOS laptop, and installing the wrong one fails at exec time, not here.
  local os
  case "$(uname -s)" in
    Linux) os="Linux" ;;
    Darwin) os="Darwin" ;;
    *) die "unsupported OS: $(uname -s)" ;;
  esac

  local tarball="stratus-red-team_${os}_${arch}.tar.gz"
  local base="https://github.com/DataDog/stratus-red-team/releases/download/${tag}"

  curl -fsSL -o "$tarball" "${base}/${tarball}" \
    || die "download failed; check the asset name at ${base}"
  curl -fsSL -o checksums.txt "${base}/checksums.txt" \
    || die "checksum file download failed"

  echo "verifying checksum"
  # sha256sum is coreutils (Linux); macOS ships shasum instead.
  local sumcmd
  if command -v sha256sum >/dev/null 2>&1; then
    sumcmd="sha256sum"
  elif command -v shasum >/dev/null 2>&1; then
    sumcmd="shasum -a 256"
  else
    die "no sha256 tool found (need sha256sum or shasum)"
  fi

  grep " ${tarball}\$" checksums.txt | $sumcmd -c - \
    || die "CHECKSUM MISMATCH -- refusing to install"

  tar -xzf "$tarball" stratus
  mkdir -p "$(dirname "$BIN")"
  install -m 0755 stratus "$BIN"
  echo "installed: $("$BIN" version 2>/dev/null || echo "$BIN")"
}

# -- catalogue ---------------------------------------------------------------
cmd_list() {
  python3 - "$CATALOGUE" <<'PY'
import sys, yaml
with open(sys.argv[1]) as fh:
    data = yaml.safe_load(fh)
srt = data.get("stratus_red_team", {})
print(f"{'TECHNIQUE':<52} {'SAFETY':<12} {'COST':>6}  PROVES")
for tid, e in (srt.get("techniques") or {}).items():
    proves = e.get("proves") or "-- negative/uncovered --"
    cost = e.get("cost", 0) or 0
    print(f"{tid:<52} {e.get('safety',''):<12} {cost:>6.2f}  {proves}")
PY
}

tech_field() {
  python3 - "$CATALOGUE" "$1" "$2" <<'PY'
import sys, yaml
cat, tech, field = sys.argv[1], sys.argv[2], sys.argv[3]
with open(cat) as fh:
    data = yaml.safe_load(fh)
entry = (data.get("stratus_red_team", {}).get("techniques") or {}).get(tech)
if entry is None:
    sys.exit(3)
v = entry.get(field)
print("" if v is None else v)
PY
}

# -- guards ------------------------------------------------------------------
check_account() {
  local actual
  actual="$(aws sts get-caller-identity --query Account --output text 2>/dev/null)" \
    || die "no usable AWS credentials. Run: aws configure"

  if [ -z "${STRATUS_ACCOUNT_ID:-}" ]; then
    cat >&2 <<EOF
error: STRATUS_ACCOUNT_ID is not set.

  Stratus detonates real attack techniques in whatever account your
  credentials point at. Confirm the target explicitly:

      export STRATUS_ACCOUNT_ID=$actual

  Current caller identity is account $actual. Only set this if that is a
  disposable lab account.
EOF
    exit 1
  fi

  [ "$STRATUS_ACCOUNT_ID" = "$actual" ] || die \
    "account guard: credentials are for $actual but STRATUS_ACCOUNT_ID is \
$STRATUS_ACCOUNT_ID. Refusing to detonate."

  note "account:  $actual (confirmed)"
  note "region:   $AWS_REGION"
}

# -- run ---------------------------------------------------------------------
cmd_detonate() {
  local technique="$1"
  local safety proves name cost

  safety="$(tech_field "$technique" safety)" \
    || die "'$technique' is not in techniques.yml. Run --list to see what is \
approved. (Stratus knows many more; add it to the catalogue deliberately.)"
  proves="$(tech_field "$technique" proves)"
  name="$(tech_field "$technique" name)"
  cost="$(tech_field "$technique" cost)"

  if [ "$safety" = "destructive" ] && [ "${ALLOW_DESTRUCTIVE:-0}" != "1" ]; then
    die "'$technique' is marked destructive. \
Re-run with ALLOW_DESTRUCTIVE=1 if you mean it."
  fi

  [ -x "$BIN" ] || die "stratus not installed -- run ./stratus.sh --install"

  echo "== detonate $technique =="
  note "name:     $name"
  note "safety:   $safety"
  note "proves:   ${proves:-'(negative test / no rule)'}"
  note "est cost: \$${cost:-0.00} per cycle"
  check_account
  echo

  echo "--- warm up ---"
  "$BIN" warmup "$technique"
  echo
  echo "--- detonate ---"
  "$BIN" detonate "$technique" --force
  echo

  echo "--- still warm (billing until cleaned up) ---"
  "$BIN" status || true
  echo
  note "clean up when done:  ./stratus.sh --cleanup $technique"
  if [ -n "$proves" ]; then
    note "CloudTrail delivery takes up to ~15 min. Then verify with:"
    note "    python3 detections/dac.py preview $proves"
  else
    note "This technique has no rule; it is a negative test. It should NOT"
    note "produce a signal in any existing rule."
  fi
}

# -- main --------------------------------------------------------------------
[ -f "$CATALOGUE" ] || die "missing $CATALOGUE"
command -v jq >/dev/null 2>&1 || die "jq is required"

case "${1:-}" in
  --install)      cmd_install ;;
  --list|"")      cmd_list ;;
  --status)       [ -x "$BIN" ] || die "stratus not installed"
                  "$BIN" status ;;
  --cleanup)      [ $# -ge 2 ] || die "--cleanup needs a technique"
                  [ -x "$BIN" ] || die "stratus not installed"
                  check_account; "$BIN" cleanup "$2" ;;
  --cleanup-all)  [ -x "$BIN" ] || die "stratus not installed"
                  check_account
                  echo "cleaning up every warm technique"
                  "$BIN" cleanup --all ;;
  -h|--help)      sed -n '2,26p' "${BASH_SOURCE[0]}" ;;
  *)              cmd_detonate "$1" ;;
esac
