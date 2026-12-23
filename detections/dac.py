#!/usr/bin/env python3
"""
dac -- detection as code for the Home-Lab honeynet.

    validate    lint every rule; no network, safe in CI
    render      print the rendered API payload for a rule
    groups      show the log groups the catalog defines, and the gaps
    deploy      upsert all rules into Kibana (idempotent)
    status      compare what is in git against what is deployed
    preview     dry-run rules against real data and report hits
    pipeline    install the custom ingest pipeline
    prune       delete deployed rules that no longer exist in git

    fleet-apply   upsert the Fleet package policies that feed the rules
    fleet-status  compare the Fleet policies in git against the live cluster

Rules are exercised with real adversary emulation, not synthetic documents --
see detections/detonate/. Atomic Red Team produces host telemetry on the
honeynet instance; Stratus Red Team produces AWS control-plane telemetry in
CloudTrail.

Credentials come from the environment; see lib/kibana.py.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))

from detections.lib import fleet  # noqa: E402
from detections.lib import kibana  # noqa: E402
from detections.lib.catalog import Catalog, CatalogError  # noqa: E402
from detections.lib.rules import RuleError, load_all  # noqa: E402

PIPELINE_DIR = HERE / "pipelines"
PIPELINE_NAME = "logs-aws.cloudwatch_logs@custom"

OK = "  ok   "
BAD = " FAIL  "
WARN = " warn  "


# -- validate -------------------------------------------------------------
def cmd_validate(args) -> int:
    catalog = Catalog.load(environment=args.env)
    try:
        rules = load_all()
    except RuleError as exc:
        print(f"{BAD} {exc}")
        return 1

    if not rules:
        print("no rules found in detections/rules/")
        return 1

    failures = 0
    for rule in rules:
        problems = rule.validate(catalog)
        if problems:
            failures += 1
            print(f"{BAD} {rule.path.name}")
            for p in problems:
                print(f"         - {p}")
        elif rule.source_kind() == "cloudtrail":
            print(f"{OK} {rule.path.name:<46} -> aws.cloudtrail (control plane)")
        elif rule.source_kind() == "endpoint":
            print(f"{OK} {rule.path.name:<46} -> "
                  f"{rule.endpoint_dataset()} (Elastic Defend)")
        else:
            group = rule.resolve_log_group(catalog)
            print(f"{OK} {rule.path.name:<46} -> {group}")

    print()
    print(f"{len(rules) - failures}/{len(rules)} rules valid "
          f"(environment: {catalog.environment})")

    stdout_only = catalog.stdout_only_services()
    if stdout_only:
        print()
        print(f"{WARN} services with no CloudWatch log group (stdout only, "
              f"collected by the external forwarder):")
        for s in stdout_only:
            print(f"         - {s}")
        print("         A CloudWatch rule against these can never fire.")

    # The rules are only as good as the inputs that feed them, so the Fleet
    # policies are linted by the same no-network command.
    failures += _validate_fleet(catalog)

    return 1 if failures else 0


def _validate_fleet(catalog: Catalog) -> int:
    policies = fleet.load_all()
    print()
    if not policies:
        print(f"{WARN} no Fleet package policies in detections/fleet/")
        return 0

    failures = 0
    for pol in policies:
        problems = pol.validate(catalog)
        if problems:
            failures += 1
            print(f"{BAD} {pol.path.name}")
            for p in problems:
                print(f"         - {p}")
        else:
            subs = ", ".join(v for _, v in pol.subscriptions(catalog))
            subs = subs or "(no log group -- configures a sensor)"
            print(f"{OK} {pol.path.name:<46} -> {subs}")

    overlaps = fleet.check_disjoint(policies, catalog)
    for problem in overlaps:
        print(f"{BAD} {problem}")
    failures += len(overlaps)

    print(f"{len(policies) - failures}/{len(policies)} Fleet policies valid")
    return failures


# -- render ---------------------------------------------------------------
def cmd_render(args) -> int:
    catalog = Catalog.load(environment=args.env)
    rules = load_all()
    matched = [r for r in rules if args.name in r.path.name or args.name == r.name]
    if not matched:
        print(f"no rule matching {args.name!r}")
        return 1
    for rule in matched:
        print(json.dumps(rule.to_payload(catalog), indent=2))
    return 0


# -- groups ---------------------------------------------------------------
def cmd_groups(args) -> int:
    catalog = Catalog.load(environment=args.env)
    print(f"environment: {catalog.environment}")
    print(f"log groups Terraform will create: {len(catalog.log_groups)}")
    print()
    for path in catalog.all_paths():
        print(f"  {path}")

    stdout_only = catalog.stdout_only_services()
    if stdout_only:
        print()
        print("stdout-only services (NOT in CloudWatch):")
        for s in stdout_only:
            print(f"  {s}")
    return 0


# -- deploy ---------------------------------------------------------------
def cmd_deploy(args) -> int:
    catalog = Catalog.load(environment=args.env)
    rules = load_all()

    failures = 0
    payloads = []
    for rule in rules:
        problems = rule.validate(catalog)
        if problems:
            failures += 1
            print(f"{BAD} {rule.path.name}: {problems[0]}")
            continue
        payloads.append(rule.to_payload(catalog))

    if failures:
        print(f"\nrefusing to deploy: {failures} rule(s) failed validation")
        return 1

    if args.dry_run:
        for p in payloads:
            print(f"would upsert: {p['rule_id']}  {p['name']}")
        return 0

    result = kibana.import_rules(payloads, overwrite=True)
    print(f"success_count: {result.get('success_count')}")
    if result.get("errors"):
        print("errors:")
        for err in result["errors"]:
            print(f"  {err.get('rule_id')}: {err.get('error', {}).get('message')}")
        return 1
    print(f"deployed {len(payloads)} rule(s)")
    return 0


# -- status ---------------------------------------------------------------
def cmd_status(args) -> int:
    catalog = Catalog.load(environment=args.env)
    rules = load_all()
    local = {r.rule_id: r for r in rules if r.raw.get("id")}

    summary = kibana.rule_status_summary()
    deployed = summary["by_id"]

    print(f"in git:    {len(local)}")
    print(f"deployed:  {summary['total']} ({summary['enabled']} enabled)")
    print()

    only_local = sorted(set(local) - set(deployed))
    only_remote = sorted(set(deployed) - set(local))
    both = sorted(set(local) & set(deployed))

    for rid in both:
        name = local[rid].name
        remote = deployed[rid]
        drift = []
        if remote.get("name") != name:
            drift.append(f"name: {remote.get('name')!r} != {name!r}")
        want = local[rid].to_payload(catalog)
        if remote.get("query") != want.get("query"):
            drift.append("query differs")
        if remote.get("severity") != want.get("severity"):
            drift.append(
                f"severity: {remote.get('severity')} != {want.get('severity')}"
            )
        if drift:
            print(f"{WARN} drift  {name}")
            for d in drift:
                print(f"         - {d}")
        else:
            print(f"{OK} synced {name}")

    for rid in only_local:
        print(f"{WARN} absent from Kibana: {local[rid].name}  (run: dac deploy)")
    for rid in only_remote:
        print(f"{WARN} deployed but not in git: {deployed[rid].get('name')}"
              f"  (run: dac prune)")

    return 1 if (only_local or only_remote) else 0


# -- preview --------------------------------------------------------------
def cmd_preview(args) -> int:
    catalog = Catalog.load(environment=args.env)
    rules = load_all()
    if args.name:
        rules = [r for r in rules if args.name in r.path.name]

    any_hits = False
    for rule in rules:
        problems = rule.validate(catalog)
        if problems:
            print(f"{BAD} {rule.name}: {problems[0]}")
            continue
        payload = rule.to_payload(catalog)
        try:
            result = kibana.preview_rule(payload, invocation_count=args.invocations)
        except kibana.KibanaError as exc:
            print(f"{BAD} {rule.name}\n         {exc}")
            continue

        logs = result.get("logs") or []
        errors = [e for entry in logs for e in (entry.get("errors") or [])]
        warnings = [w for entry in logs for w in (entry.get("warnings") or [])]
        hits = sum(entry.get("duration", 0) and 0 or 0 for entry in logs)
        # The preview API reports created signals per invocation.
        created = sum(
            entry.get("createdSignalsCount", 0) or 0 for entry in logs
        )

        if errors:
            print(f"{BAD} {rule.name}")
            for e in errors[:3]:
                print(f"         - {e}")
        elif created:
            any_hits = True
            print(f"{OK} {rule.name:<50} {created} signal(s)")
        else:
            print(f"{WARN} {rule.name:<50} 0 signals")
            for w in warnings[:2]:
                print(f"         - {w}")

    if not any_hits:
        print("\nNo rule produced a signal. Expected until telemetry exists -- "
              "detonate first (see detections/detonate/).")
    return 0


# -- pipeline -------------------------------------------------------------
def cmd_pipeline(args) -> int:
    path = PIPELINE_DIR / f"{PIPELINE_NAME}.json"
    if not path.exists():
        print(f"missing {path}")
        return 1
    body = json.loads(path.read_text(encoding="utf-8"))
    kibana.es_put(f"_ingest/pipeline/{PIPELINE_NAME}", body)
    print(f"installed ingest pipeline: {PIPELINE_NAME}")
    print("It runs automatically for logs-aws.cloudwatch_logs-* "
          "(the integration's @custom hook).")
    return 0


# -- fleet ----------------------------------------------------------------
def _fleet_checked(catalog: Catalog) -> list:
    """Load the policies and refuse to go near Fleet if any is invalid."""
    policies = fleet.load_all()
    if not policies:
        raise fleet.FleetError(fleet.FLEET_DIR, "no package policy files found")

    bad = 0
    for pol in policies:
        for problem in pol.validate(catalog):
            print(f"{BAD} {pol.path.name}: {problem}")
            bad += 1
    for problem in fleet.check_disjoint(policies, catalog):
        print(f"{BAD} {problem}")
        bad += 1

    if bad:
        raise fleet.FleetError(
            fleet.FLEET_DIR, f"{bad} problem(s); run `dac validate`"
        )
    return policies


def cmd_fleet_apply(args) -> int:
    catalog = Catalog.load(environment=args.env)
    policies = _fleet_checked(catalog)
    live = {p["id"]: p for p in kibana.list_package_policies()}

    for pol in policies:
        payload = pol.to_payload(catalog, live=live.get(pol.policy_id))

        if args.dry_run:
            verb = "update" if pol.policy_id in live else "create"
            print(f"would {verb}: {pol.policy_id}  {pol.name}")
            if args.verbose:
                print(json.dumps(payload, indent=2))
            continue

        if pol.policy_id in live:
            kibana.update_package_policy(pol.policy_id, payload)
            print(f"{OK} updated {pol.policy_id:<24} {pol.name}")
        else:
            kibana.create_package_policy(pol.policy_id, payload)
            print(f"{OK} created {pol.policy_id:<24} {pol.name}")

    if not args.dry_run:
        print()
        print(f"applied {len(policies)} package policy(ies) to Fleet "
              f"(environment: {catalog.environment})")
        print("The agent picks up the new revision on its next checkin; "
              "`dac fleet-status` confirms.")
    return 0


def cmd_fleet_status(args) -> int:
    catalog = Catalog.load(environment=args.env)
    policies = fleet.load_all()
    if not policies:
        print("no package policy files in detections/fleet/")
        return 1

    local = {p.policy_id: p for p in policies}
    live_all = kibana.list_package_policies()
    live = {p["id"]: p for p in live_all}

    # Anything else riding the same agent policies is drift too -- an input
    # nobody declared is exactly how the cluster drifted from git before.
    agent_policies = {p.agent_policy for p in policies}
    unmanaged = [
        p for p in live_all
        if p["id"] not in local
        and agent_policies & set(p.get("policy_ids") or [p.get("policy_id")])
    ]

    print(f"in git:    {len(local)}")
    print(f"live:      {len(live_all)} package policy(ies) in Fleet")
    print(f"env:       {catalog.environment}")
    print()

    drifted = 0
    for pid, pol in local.items():
        if pid not in live:
            drifted += 1
            print(f"{WARN} absent from Fleet: {pol.name} ({pid})"
                  f"  (run: dac fleet-apply)")
            continue
        problems = pol.drift_against(live[pid], catalog)
        if problems:
            drifted += 1
            print(f"{WARN} drift  {pol.name}")
            for problem in problems:
                print(f"         - {problem}")
        else:
            subs = ", ".join(v for _, v in pol.subscriptions(catalog))
            subs = subs or "(no log group -- configures a sensor)"
            print(f"{OK} synced {pol.name:<28} {subs}")

    for p in unmanaged:
        drifted += 1
        print(f"{WARN} live but not in git: {p['name']} ({p['id']}) on "
              f"{p.get('policy_ids') or p.get('policy_id')}")
        print("         Add a file for it in detections/fleet/ or delete it "
              "in Fleet; an undeclared input is how this drifted before.")

    print()
    if drifted:
        print(f"{drifted} package policy(ies) differ from git")
    else:
        print("Fleet matches git.")
    return 1 if drifted else 0


# -- prune ----------------------------------------------------------------
def cmd_prune(args) -> int:
    rules = load_all()
    local_ids = {r.rule_id for r in rules if r.raw.get("id")}
    summary = kibana.rule_status_summary()
    orphans = [
        (rid, r.get("name"))
        for rid, r in summary["by_id"].items()
        if rid not in local_ids
    ]
    if not orphans:
        print("nothing to prune")
        return 0
    for rid, name in orphans:
        if args.dry_run:
            print(f"would delete: {name} ({rid})")
        else:
            kibana.delete_rule(rid)
            print(f"deleted: {name}")
    return 0


# -- main -----------------------------------------------------------------
def main() -> int:
    ap = argparse.ArgumentParser(prog="dac", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--env", default=None,
                    help="environment slug for log group paths (default: dev, "
                         "or $HONEYNET_ENV)")
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("validate", help="lint rules, no network").set_defaults(
        func=cmd_validate)
    sub.add_parser("groups", help="show catalog log groups").set_defaults(
        func=cmd_groups)

    p = sub.add_parser("render", help="print a rule's API payload")
    p.add_argument("name")
    p.set_defaults(func=cmd_render)

    p = sub.add_parser("deploy", help="upsert rules into Kibana")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(func=cmd_deploy)

    sub.add_parser("status", help="git vs deployed").set_defaults(func=cmd_status)

    p = sub.add_parser("preview", help="dry-run rules against real data")
    p.add_argument("name", nargs="?")
    p.add_argument("--invocations", type=int, default=1)
    p.set_defaults(func=cmd_preview)

    sub.add_parser("pipeline", help="install the custom ingest pipeline"
                   ).set_defaults(func=cmd_pipeline)

    p = sub.add_parser("fleet-apply",
                       help="upsert Fleet package policies (idempotent)")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--verbose", action="store_true",
                   help="with --dry-run, print the rendered payloads")
    p.set_defaults(func=cmd_fleet_apply)

    sub.add_parser("fleet-status", help="Fleet: git vs live").set_defaults(
        func=cmd_fleet_status)

    p = sub.add_parser("prune", help="delete deployed rules absent from git")
    p.add_argument("--dry-run", action="store_true")
    p.set_defaults(func=cmd_prune)

    args = ap.parse_args()
    try:
        return args.func(args)
    except (kibana.KibanaError, CatalogError, RuleError,
            fleet.FleetError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
