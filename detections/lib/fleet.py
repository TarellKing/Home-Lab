"""
Fleet package policy loading, validation and rendering.

The Fleet configuration decides which CloudWatch log groups reach the stack
and under which dataset. Nothing downstream can fix it being wrong: a rule
scoped on `event.dataset == "aws.cloudtrail"` cannot fire if the agent ships
the same bytes as `aws.cloudwatch_logs`, and the agent reports healthy either
way. So the package policies belong in git next to the rules they feed.

A file here is declarative, like a rule. It never writes a log group path --
it names the catalog subscription (`cloudtrail`, `service_prefix`,
`host_prefix`) and the path is derived for the current `--env`.

----------------------------------------------------------------------------
Two things about the Fleet package policy API that cost a long afternoon:

 1. It accepts a "simplified" format (inputs as an object keyed by
    `<type>-<policy_template>`, vars as bare scalars) and a full format
    (inputs as an array, vars as {"type": ..., "value": ...} objects). It does
    NOT accept a mix, and the error it returns for a mix does not say so.
    This module always emits the full format, which is also what the API
    returns on read -- so what is applied and what is read back are the same
    shape and a diff means something.

 2. Creating through the simplified format triggers validation of inputs this
    policy does not enable. The `aws` package ships securityhub, inspector and
    guardduty inputs that each demand required vars, and the create is
    rejected for missing vars on inputs that are switched off. The full format
    does not do this.
----------------------------------------------------------------------------
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

import yaml

from .catalog import Catalog, CatalogError

FLEET_DIR = Path(__file__).resolve().parents[1] / "fleet"

REQUIRED = ("id", "name", "agent_policy", "package", "inputs")

# A stream names exactly one catalog subscription. The value is the var key
# the aws package expects for it: an exact group name, or a prefix.
SOURCES = {
    "cloudtrail": ("log_group_name", "cloudtrail_log_group"),
    "service_prefix": ("log_group_name_prefix", "service_log_group_prefix"),
    "host_prefix": ("log_group_name_prefix", "host_log_group_prefix"),
}

# Derived, never authored. A file that sets these by hand has pinned an
# environment into git and defeats the point of --env.
DERIVED_VARS = {"log_group_name", "log_group_name_prefix"}


class FleetError(RuntimeError):
    def __init__(self, path: Path, message: str):
        self.path = path
        super().__init__(f"{path.name}: {message}")


def _var(value):
    """Wrap a scalar in the full format's {type, value} envelope."""
    return {"type": "bool" if isinstance(value, bool) else "text", "value": value}


@dataclass
class PackagePolicy:
    path: Path
    raw: dict

    @property
    def policy_id(self) -> str:
        return self.raw["id"]

    @property
    def name(self) -> str:
        return self.raw["name"]

    @property
    def agent_policy(self) -> str:
        return self.raw["agent_policy"]

    # -- validation -------------------------------------------------------
    def validate(self, catalog: Catalog) -> list[str]:
        problems: list[str] = []
        r = self.raw

        for key in REQUIRED:
            if key not in r:
                problems.append(f"missing required key {key!r}")
        if problems:
            return problems

        pkg = r["package"]
        if not isinstance(pkg, dict) or not {"name", "version"} <= set(pkg):
            problems.append("package must be a mapping with 'name' and 'version'")

        if not isinstance(r["inputs"], list) or not r["inputs"]:
            problems.append("inputs must be a non-empty list")
            return problems

        for n, inp in enumerate(r["inputs"]):
            where = f"inputs[{n}]"
            if not isinstance(inp, dict):
                problems.append(f"{where} must be a mapping")
                continue
            if "type" not in inp:
                problems.append(f"{where} needs a 'type'")
            streams = inp.get("streams")
            if streams is None and inp.get("config") is not None:
                streams = []
            if not isinstance(streams, list):
                problems.append(f"{where} needs a 'streams' list")
                continue
            if not streams and inp.get("config") is None:
                problems.append(
                    f"{where} needs a non-empty 'streams' list, or a 'config' "
                    f"block for a package that configures itself (endpoint)"
                )
                continue

            for m, st in enumerate(streams):
                sw = f"{where}.streams[{m}]"
                if not isinstance(st, dict):
                    problems.append(f"{sw} must be a mapping")
                    continue
                if not st.get("dataset"):
                    problems.append(f"{sw} needs a 'dataset'")

                src = st.get("source")
                if src is None:
                    # Only CloudWatch inputs resolve a log group. Requiring a
                    # subscription of every stream is what kept non-AWS
                    # packages (endpoint, system) out of this directory.
                    if inp.get("type") == "aws-cloudwatch":
                        problems.append(
                            f"{sw} needs a 'source' mapping naming the catalog "
                            f"subscription; one of: {', '.join(sorted(SOURCES))}"
                        )
                elif not isinstance(src, dict):
                    problems.append(f"{sw} 'source' must be a mapping")
                else:
                    chosen = [k for k, v in src.items() if v]
                    unknown = [k for k in src if k not in SOURCES]
                    if unknown:
                        problems.append(
                            f"{sw} unknown source key(s) {unknown}; "
                            f"valid: {', '.join(sorted(SOURCES))}"
                        )
                    elif len(chosen) != 1:
                        problems.append(
                            f"{sw} source must select exactly one subscription, "
                            f"got {len(chosen)}"
                        )

                authored = set(st.get("vars") or {}) & DERIVED_VARS
                if authored:
                    problems.append(
                        f"{sw} must not set {sorted(authored)} -- it is derived "
                        f"from the catalog for the current --env"
                    )

        if not str(r.get("description", "")).strip():
            problems.append("description is empty")

        return problems

    # -- rendering --------------------------------------------------------
    def subscriptions(self, catalog: Catalog) -> list[tuple[str, str]]:
        """(var key, resolved value) for every stream, in order."""
        out = []
        for inp in self.raw["inputs"]:
            for st in (inp.get("streams") or []):
                src = st.get("source") or {}
                key = next((k for k, v in src.items() if v), None)
                if key is None:
                    continue
                var_key, method = SOURCES[key]
                out.append((var_key, getattr(catalog, method)()))
        return out

    def to_payload(self, catalog: Catalog, live: dict | None = None) -> dict:
        """The Fleet API payload for this file.

        `live` is the package policy as Fleet currently holds it. Pass it when
        applying: a file declares the config it means to pin, not the whole
        object, so the declared keys are merged over what is there rather than
        replacing it. Without that, applying this file would delete the
        settings it simply does not mention -- Fleet's own artifact_manifest
        among them. Drift calls this without `live`, because there the point
        is to compare exactly what the file claims.
        """
        r = self.raw

        inputs = []
        for inp in r["inputs"]:
            streams = []
            for st in (inp.get("streams") or []):
                src = st.get("source") or {}
                key = next((k for k, v in src.items() if v), None)

                # The derived subscription leads the var map so a rendered
                # payload reads top-down like the thing it configures.
                svars = {}
                if key is not None:
                    var_key, method = SOURCES[key]
                    svars[var_key] = _var(getattr(catalog, method)())
                for k, v in (st.get("vars") or {}).items():
                    svars[k] = _var(v)

                streams.append({
                    "enabled": bool(st.get("enabled", True)),
                    "data_stream": {
                        "type": st.get("type", "logs"),
                        "dataset": st["dataset"],
                    },
                    "vars": svars,
                })

            rendered = {
                "type": inp["type"],
                "enabled": bool(inp.get("enabled", True)),
                "streams": streams,
            }
            if inp.get("policy_template"):
                rendered["policy_template"] = inp["policy_template"]
            if inp.get("config") is not None:
                cfg = inp["config"]
                if live is not None:
                    base = _live_input_config(live, inp["type"])
                    if base:
                        cfg = _merge_config(base, cfg)
                rendered["config"] = cfg
            inputs.append(rendered)

        return {
            "name": r["name"],
            "namespace": r.get("namespace", "default"),
            "description": " ".join(str(r.get("description", "")).split()),
            "policy_id": r["agent_policy"],
            "package": {
                "name": r["package"]["name"],
                "version": str(r["package"]["version"]),
            },
            "vars": {k: _var(v) for k, v in (r.get("vars") or {}).items()},
            "inputs": inputs,
        }

    # -- drift ------------------------------------------------------------
    def drift_against(self, live: dict, catalog: Catalog) -> list[str]:
        """What differs between this file and a live package policy.

        Compares only what the file declares. Fleet fills in `compiled_stream`,
        stream ids, `revision` and the package title on read; those are
        outputs, not configuration, and comparing them would make every policy
        look permanently dirty.
        """
        want = self.to_payload(catalog)
        out: list[str] = []

        for key in ("name", "namespace", "description"):
            if live.get(key) != want[key]:
                out.append(f"{key}: {live.get(key)!r} != {want[key]!r}")

        live_agent = live.get("policy_ids") or [live.get("policy_id")]
        if want["policy_id"] not in live_agent:
            out.append(
                f"agent_policy: {live_agent} does not include "
                f"{want['policy_id']!r}"
            )

        if live.get("package", {}).get("name") != want["package"]["name"]:
            out.append(
                f"package: {live.get('package', {}).get('name')!r} != "
                f"{want['package']['name']!r}"
            )
        if live.get("package", {}).get("version") != want["package"]["version"]:
            out.append(
                f"package version: {live.get('package', {}).get('version')} != "
                f"{want['package']['version']} (upgrade in git, then apply)"
            )

        out += _diff_vars("vars", live.get("vars") or {}, want["vars"])

        live_inputs = [i for i in (live.get("inputs") or []) if i.get("enabled")]
        want_inputs = [i for i in want["inputs"] if i["enabled"]]
        if len(live_inputs) != len(want_inputs):
            out.append(
                f"enabled inputs: {len(live_inputs)} live != "
                f"{len(want_inputs)} in git"
            )
            return out

        for live_in, want_in in zip(live_inputs, want_inputs):
            tag = want_in.get("policy_template") or want_in["type"]
            if live_in.get("type") != want_in["type"]:
                out.append(
                    f"input {tag}: type {live_in.get('type')!r} != "
                    f"{want_in['type']!r}"
                )
            if live_in.get("policy_template") != want_in.get("policy_template"):
                out.append(
                    f"input {tag}: policy_template "
                    f"{live_in.get('policy_template')!r} != "
                    f"{want_in.get('policy_template')!r}"
                )

            if want_in.get("config") is not None:
                out += _diff_config(
                    f"input {tag} config",
                    live_in.get("config") or {},
                    want_in["config"],
                )

            live_st = [s for s in (live_in.get("streams") or []) if s.get("enabled")]
            want_st = [s for s in want_in["streams"] if s["enabled"]]
            if len(live_st) != len(want_st):
                out.append(
                    f"input {tag}: {len(live_st)} enabled stream(s) live != "
                    f"{len(want_st)} in git"
                )
                continue

            for ls, ws in zip(live_st, want_st):
                ds_live = (ls.get("data_stream") or {}).get("dataset")
                ds_want = ws["data_stream"]["dataset"]
                if ds_live != ds_want:
                    # The bug this whole directory exists to prevent.
                    out.append(
                        f"input {tag}: dataset {ds_live!r} != {ds_want!r} -- "
                        f"rules scoped on {ds_want!r} cannot fire"
                    )
                out += _diff_vars(
                    f"input {tag} [{ds_want}]",
                    ls.get("vars") or {},
                    ws["vars"],
                )

        return out


def _live_input_config(live: dict, input_type: str) -> dict:
    for i in (live.get("inputs") or []):
        if i.get("type") == input_type:
            return i.get("config") or {}
    return {}


def _merge_config(base: dict, over: dict) -> dict:
    """`over` wins key by key, at any depth; the rest of `base` survives."""
    out = dict(base)
    for k, v in over.items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = _merge_config(out[k], v)
        else:
            out[k] = v
    return out


def _diff_config(where: str, live: dict, want: dict) -> list[str]:
    """Differences in an input's `config`, for the keys the file declares.

    Fleet maintains `artifact_manifest` and the manifest versions itself, so a
    file declares only the settings it means to pin and this walks just those.
    What matters here is the protection modes: flip malware to `prevent` and
    Defend starts blocking the detonations, so the rules stop firing and the
    lab looks healthy while testing nothing.
    """
    out: list[str] = []
    for key in sorted(want):
        w = want[key]
        if key not in live:
            out.append(f"{where}: live is missing {key!r}")
            continue
        lv = live[key]
        if isinstance(w, dict) and isinstance(lv, dict):
            out += _diff_config(f"{where}.{key}", lv, w)
        elif lv != w:
            out.append(f"{where}.{key}: {lv!r} != {w!r}")
    return out


def _diff_vars(where: str, live: dict, want: dict) -> list[str]:
    out = []
    for key in sorted(set(live) | set(want)):
        if key not in want:
            out.append(f"{where}: live has extra var {key!r}="
                       f"{(live[key] or {}).get('value')!r}")
        elif key not in live:
            out.append(f"{where}: missing var {key!r}="
                       f"{want[key]['value']!r}")
        else:
            lv = (live[key] or {}).get("value")
            wv = want[key]["value"]
            if lv != wv:
                out.append(f"{where}: {key} = {lv!r} != {wv!r}")
    return out


# -- module-level ---------------------------------------------------------
def load_all(fleet_dir: Path | None = None) -> list[PackagePolicy]:
    fleet_dir = fleet_dir or FLEET_DIR
    if not fleet_dir.exists():
        return []

    out: list[PackagePolicy] = []
    seen: dict[str, Path] = {}

    for path in sorted(fleet_dir.glob("*.y*ml")):
        with path.open("r", encoding="utf-8") as fh:
            try:
                raw = yaml.safe_load(fh)
            except yaml.YAMLError as exc:
                raise FleetError(path, f"not valid YAML: {exc}") from exc

        if not isinstance(raw, dict):
            raise FleetError(path, "top level must be a mapping")

        pid = raw.get("id")
        if pid in seen:
            raise FleetError(
                path, f"duplicate id {pid!r}, already used by {seen[pid].name}"
            )
        if pid:
            seen[pid] = path

        out.append(PackagePolicy(path=path, raw=raw))

    return out


def check_disjoint(policies: list[PackagePolicy], catalog: Catalog) -> list[str]:
    """No subscription may swallow another.

    The three prefixes are split on purpose. A single `/honeynet/<env>/`
    prefix also matches the CloudTrail log group, so every CloudTrail event
    would be ingested twice -- once parsed as `aws.cloudtrail` by the
    cloudtrail input and once raw as `aws.cloudwatch_logs` by the prefix one.
    Doubled events quietly break any threshold rule that counts them.
    """
    subs: list[tuple[str, str, str]] = []  # (file, var key, value)
    for pol in policies:
        try:
            for var_key, value in pol.subscriptions(catalog):
                subs.append((pol.path.name, var_key, value))
        except (CatalogError, KeyError, StopIteration):
            continue  # validate() reports the real problem

    problems = []
    for i, (fa, ka, va) in enumerate(subs):
        for fb, kb, vb in subs[i + 1:]:
            if _swallows(ka, va, kb, vb) or _swallows(kb, vb, ka, va):
                problems.append(
                    f"{fa} ({va}) and {fb} ({vb}) overlap -- the same log "
                    f"group would be ingested twice, under two datasets"
                )
    return problems


def _swallows(key_a: str, val_a: str, key_b: str, val_b: str) -> bool:
    """Does subscription A cover B?"""
    if key_a.endswith("_prefix"):
        return val_b.startswith(val_a)
    return key_b == key_a and val_a == val_b
