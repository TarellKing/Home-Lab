"""
Rule loading, validation and rendering.

A rule on disk is declarative YAML. This module turns it into a Kibana
detection engine payload, resolving `source:` into a concrete log group
constraint via the catalog so no rule hardcodes a path.

Validation is deliberately strict and runs with no network access, so CI can
catch a typo'd service name or an impossible stream before anything is
deployed.
"""

from __future__ import annotations

import re
import uuid
from dataclasses import dataclass
from pathlib import Path

import yaml

from .catalog import Catalog, CatalogError

RULES_DIR = Path(__file__).resolve().parents[1] / "rules"

# A rule's source kind picks the index it reads. Honeynet host and service
# telemetry arrives through CloudWatch Logs; AWS control-plane activity (what
# Stratus Red Team detonates) arrives through CloudTrail.
CLOUDWATCH_INDEX = ["logs-aws.cloudwatch_logs-*"]
CLOUDTRAIL_INDEX = ["logs-aws.cloudtrail-*"]
# Elastic Defend writes one data stream per event category. A rule names the
# category it reads, because `logs-endpoint.events.*` unscoped would make a
# process rule wake up for every DNS answer on every endpoint.
ENDPOINT_INDEX = ["logs-endpoint.events.*"]
DEFAULT_INDEX = CLOUDWATCH_INDEX

# The categories Defend ships. `security` is Windows-only; the rest are
# emitted on every platform the corp-endpoints policy covers.
VALID_ENDPOINT_EVENTS = (
    "process", "network", "file", "registry", "library", "api", "security",
)

VALID_SEVERITY = ("low", "medium", "high", "critical")
VALID_TYPE = ("query", "threshold", "eql", "new_terms")
VALID_LANGUAGE = ("kuery", "lucene", "eql")

REQUIRED = ("id", "name", "description", "severity", "risk_score", "type", "query")

# Interval strings the detection engine accepts, e.g. 5m, 1h, 30s.
DURATION_RE = re.compile(r"^\d+[smhd]$")


class RuleError(RuntimeError):
    def __init__(self, path: Path, message: str):
        self.path = path
        super().__init__(f"{path.name}: {message}")


@dataclass
class Rule:
    path: Path
    raw: dict

    # -- convenience accessors -------------------------------------------
    @property
    def rule_id(self) -> str:
        return self.raw["id"]

    @property
    def name(self) -> str:
        return self.raw["name"]

    @property
    def type(self) -> str:
        return self.raw.get("type", "query")

    # -- validation -------------------------------------------------------
    def validate(self, catalog: Catalog) -> list[str]:
        """Return a list of human-readable problems; empty means valid."""
        problems: list[str] = []
        r = self.raw

        for key in REQUIRED:
            if key not in r:
                problems.append(f"missing required key {key!r}")
        if problems:
            return problems

        try:
            uuid.UUID(str(r["id"]))
        except (ValueError, AttributeError, TypeError):
            problems.append(f"id {r['id']!r} is not a UUID (it becomes rule_id)")

        if r["severity"] not in VALID_SEVERITY:
            problems.append(
                f"severity {r['severity']!r} invalid; use one of {VALID_SEVERITY}"
            )

        score = r["risk_score"]
        if not isinstance(score, int) or not 0 <= score <= 100:
            problems.append(f"risk_score must be an int 0-100, got {score!r}")

        if r["type"] not in VALID_TYPE:
            problems.append(f"type {r['type']!r} invalid; use one of {VALID_TYPE}")

        lang = r.get("language", "kuery")
        if lang not in VALID_LANGUAGE:
            problems.append(f"language {lang!r} invalid; use one of {VALID_LANGUAGE}")
        if r["type"] == "eql" and lang != "eql":
            problems.append("type 'eql' requires language 'eql'")

        for key in ("interval", "lookback"):
            if key in r and not DURATION_RE.match(str(r[key])):
                problems.append(f"{key} {r[key]!r} is not a duration like '5m'")

        # The important check: does the source actually exist, and does it
        # actually reach the index the rule will read?
        src = r.get("source")
        if src is None:
            problems.append(
                "missing 'source' block; a rule must name the catalog entry it "
                "watches so its log group can be derived"
            )
        elif not isinstance(src, dict):
            problems.append("'source' must be a mapping")
        elif not ({"service", "host", "cloudtrail", "endpoint"} & set(src)):
            problems.append(
                "source must contain one of: 'service' (+stream), "
                "'host' (+stream), 'cloudtrail: true', or "
                "'endpoint: <event category>'"
            )
        elif self.source_kind() == "endpoint":
            ev = src["endpoint"]
            if ev not in VALID_ENDPOINT_EVENTS:
                problems.append(
                    f"source.endpoint {ev!r} is not an Elastic Defend event "
                    f"category; one of: {', '.join(VALID_ENDPOINT_EVENTS)}"
                )
        elif self.source_kind() != "cloudtrail":
            if "stream" not in src:
                problems.append("source needs a 'stream'")
            else:
                try:
                    self.resolve_log_group(catalog)
                except CatalogError as exc:
                    problems.append(str(exc))

        if r["type"] == "threshold":
            th = r.get("threshold")
            if not isinstance(th, dict) or "value" not in th:
                problems.append("type 'threshold' requires a threshold.value")
            elif not isinstance(th["value"], int) or th["value"] < 1:
                problems.append("threshold.value must be a positive int")

        if not r.get("description", "").strip():
            problems.append("description is empty")

        if len(r.get("tags") or []) == 0:
            problems.append("at least one tag is required (use the service name)")

        return problems

    # -- rendering --------------------------------------------------------
    def source_kind(self) -> str:
        src = self.raw.get("source") or {}
        if src.get("cloudtrail"):
            return "cloudtrail"
        if "endpoint" in src:
            return "endpoint"
        if "service" in src:
            return "service"
        if "host" in src:
            return "host"
        raise CatalogError(
            "source must contain 'service', 'host', 'cloudtrail: true', "
            "or 'endpoint: <event category>'"
        )

    def index_for(self) -> list[str]:
        if self.raw.get("index"):
            return list(self.raw["index"])
        if self.source_kind() == "cloudtrail":
            return list(CLOUDTRAIL_INDEX)
        if self.source_kind() == "endpoint":
            return list(ENDPOINT_INDEX)
        return list(CLOUDWATCH_INDEX)

    def endpoint_dataset(self) -> str:
        """The Defend data stream this rule reads, e.g. endpoint.events.process."""
        return f"endpoint.events.{self.raw['source']['endpoint']}"

    def resolve_log_group(self, catalog: Catalog) -> str:
        src = self.raw["source"]
        if "service" in src:
            return catalog.service_log_group(src["service"], src["stream"])
        if "host" in src:
            return catalog.host_log_group(src["host"], src["stream"])
        raise CatalogError(
            "cloudtrail and endpoint rules have no log group; they read the "
            "aws.cloudtrail and endpoint.events.* data streams"
        )

    def scope_clause(self, catalog: Catalog) -> str:
        """The constraint that pins a rule to exactly one telemetry source."""
        if self.source_kind() == "cloudtrail":
            return 'event.dataset: "aws.cloudtrail"'
        if self.source_kind() == "endpoint":
            return f'event.dataset: "{self.endpoint_dataset()}"'
        return f'aws.cloudwatch.log_group: "{self.resolve_log_group(catalog)}"'

    def scoped_query(self, catalog: Catalog) -> str:
        """Prefix the rule's query with its source constraint."""
        body = self.raw["query"].strip()

        if self.type == "eql":
            # EQL composes its own `where` clauses, so the rule file embeds the
            # placeholder and we substitute the resolved value.
            if self.source_kind() == "cloudtrail":
                return body.replace("__SCOPE__", 'event.dataset == "aws.cloudtrail"')
            if self.source_kind() == "endpoint":
                return body.replace(
                    "__SCOPE__",
                    f'event.dataset == "{self.endpoint_dataset()}"',
                )
            return body.replace(
                "__SCOPE__",
                f'aws.cloudwatch.log_group == "{self.resolve_log_group(catalog)}"',
            )

        return f"{self.scope_clause(catalog)} and ({body})"

    def to_payload(self, catalog: Catalog, index: list[str] | None = None) -> dict:
        r = self.raw
        interval = r.get("interval", "5m")
        lookback = r.get("lookback", "1m")

        payload: dict = {
            "rule_id": r["id"],
            "name": r["name"],
            "description": " ".join(r["description"].split()),
            "severity": r["severity"],
            "risk_score": r["risk_score"],
            "type": r["type"],
            "index": index or self.index_for(),
            "interval": interval,
            "from": f"now-{_sum_duration(interval, lookback)}",
            "to": "now",
            "enabled": bool(r.get("enabled", True)),
            "tags": list(r.get("tags") or []),
            "author": r.get("author") or ["Home-Lab detections"],
            "license": r.get("license", "Apache-2.0"),
            "query": self.scoped_query(catalog),
        }

        if self.type != "eql":
            payload["language"] = r.get("language", "kuery")
        else:
            payload["language"] = "eql"

        if self.type == "threshold":
            payload["threshold"] = r["threshold"]
        if self.type == "new_terms":
            payload["new_terms_fields"] = r["new_terms_fields"]
            payload["history_window_start"] = r.get(
                "history_window_start", "now-7d"
            )

        for src_key, dst_key in (
            ("threat", "threat"),
            ("false_positives", "false_positives"),
            ("references", "references"),
            ("investigation", "note"),
            ("setup", "setup"),
            ("max_signals", "max_signals"),
        ):
            if src_key in r and r[src_key]:
                value = r[src_key]
                if isinstance(value, str):
                    value = value.strip()
                payload[dst_key] = value

        return payload


# -- module-level helpers -------------------------------------------------
def load_all(rules_dir: Path | None = None) -> list[Rule]:
    rules_dir = rules_dir or RULES_DIR
    if not rules_dir.exists():
        return []

    out: list[Rule] = []
    seen_ids: dict[str, Path] = {}

    for path in sorted(rules_dir.glob("*.y*ml")):
        with path.open("r", encoding="utf-8") as fh:
            try:
                raw = yaml.safe_load(fh)
            except yaml.YAMLError as exc:
                raise RuleError(path, f"not valid YAML: {exc}") from exc

        if not isinstance(raw, dict):
            raise RuleError(path, "top level must be a mapping")

        rid = raw.get("id")
        if rid in seen_ids:
            raise RuleError(
                path, f"duplicate id {rid!r}, already used by {seen_ids[rid].name}"
            )
        if rid:
            seen_ids[rid] = path

        out.append(Rule(path=path, raw=raw))

    return out


def _sum_duration(*durations: str) -> str:
    """Add duration strings and return seconds, e.g. ('5m','1m') -> '360s'."""
    unit_seconds = {"s": 1, "m": 60, "h": 3600, "d": 86400}
    total = 0
    for d in durations:
        d = str(d).strip()
        if not DURATION_RE.match(d):
            continue
        total += int(d[:-1]) * unit_seconds[d[-1]]
    return f"{total or 360}s"
