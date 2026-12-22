"""
Minimal Kibana detection engine + Elasticsearch client.

Credentials come from the environment only -- never from a file in the repo:

    KIBANA_URL        default http://localhost:5601
    ELASTICSEARCH_URL default http://localhost:9200
    ELASTIC_USER      default elastic
    ELASTIC_PASSWORD  required

The stack's .env already holds these, so the usual invocation from the repo
root is:

    set -a; . stack/.env; set +a
    python3 detections/dac.py status
"""

from __future__ import annotations

import json
import os
import sys

import requests

KIBANA_URL = os.environ.get("KIBANA_URL", "http://localhost:5601").rstrip("/")
ES_URL = os.environ.get("ELASTICSEARCH_URL", "http://localhost:9200").rstrip("/")
USER = os.environ.get("ELASTIC_USER", "elastic")
PASSWORD = os.environ.get("ELASTIC_PASSWORD", "")

TIMEOUT = int(os.environ.get("DAC_TIMEOUT", "60"))

HEADERS = {
    "kbn-xsrf": "true",
    "Content-Type": "application/json",
    "elastic-api-version": "2023-10-31",
}


class KibanaError(RuntimeError):
    pass


def _auth():
    if not PASSWORD:
        raise KibanaError(
            "ELASTIC_PASSWORD is not set. From the repo root, run:\n"
            "    set -a; . stack/.env; set +a"
        )
    return (USER, PASSWORD)


def _request(method: str, url: str, headers: dict | None = None, **kw):
    try:
        resp = requests.request(
            method, url, auth=_auth(), headers=headers or HEADERS,
            timeout=TIMEOUT, **kw
        )
    except requests.RequestException as exc:
        raise KibanaError(f"{method} {url} failed: {exc}") from exc
    return resp


def _json_or_raise(resp, context: str):
    if resp.status_code >= 400:
        detail = resp.text[:600]
        raise KibanaError(f"{context}: HTTP {resp.status_code}\n{detail}")
    if not resp.text:
        return {}
    try:
        return resp.json()
    except json.JSONDecodeError as exc:
        raise KibanaError(f"{context}: response was not JSON: {exc}") from exc


# -- detection engine -----------------------------------------------------
def list_rules(per_page: int = 500) -> list[dict]:
    resp = _request(
        "GET",
        f"{KIBANA_URL}/api/detection_engine/rules/_find",
        params={"per_page": per_page, "page": 1},
    )
    return _json_or_raise(resp, "list rules").get("data", [])


def import_rules(payloads: list[dict], overwrite: bool = True) -> dict:
    """Idempotent upsert. _import with overwrite is a true create-or-update."""
    ndjson = "\n".join(json.dumps(p) for p in payloads)
    files = {"file": ("rules.ndjson", ndjson, "application/x-ndjson")}
    # Content-Type is set by requests for the multipart body.
    headers = {k: v for k, v in HEADERS.items() if k != "Content-Type"}
    try:
        resp = requests.post(
            f"{KIBANA_URL}/api/detection_engine/rules/_import",
            params={"overwrite": str(overwrite).lower()},
            auth=_auth(),
            headers=headers,
            files=files,
            timeout=TIMEOUT,
        )
    except requests.RequestException as exc:
        raise KibanaError(f"import failed: {exc}") from exc
    return _json_or_raise(resp, "import rules")


def delete_rule(rule_id: str) -> dict:
    resp = _request(
        "DELETE",
        f"{KIBANA_URL}/api/detection_engine/rules",
        params={"rule_id": rule_id},
    )
    return _json_or_raise(resp, f"delete {rule_id}")


def preview_rule(payload: dict, invocation_count: int = 1) -> dict:
    """Dry-run a rule against real data without creating signals."""
    body = dict(payload)
    body.pop("rule_id", None)
    body.pop("enabled", None)
    body["invocationCount"] = invocation_count
    body["timeframeEnd"] = "now"
    resp = _request(
        "POST",
        f"{KIBANA_URL}/api/detection_engine/rules/preview",
        data=json.dumps(body),
    )
    return _json_or_raise(resp, f"preview {payload.get('name')}")


def rule_status_summary() -> dict:
    """Health snapshot: how many rules exist, how many are enabled."""
    rules = list_rules()
    return {
        "total": len(rules),
        "enabled": sum(1 for r in rules if r.get("enabled")),
        "by_id": {r.get("rule_id"): r for r in rules},
    }


# -- fleet ----------------------------------------------------------------
# Fleet is not versioned by `elastic-api-version`; sending the detection
# engine's value makes some of its endpoints 400.
FLEET_HEADERS = {"kbn-xsrf": "true", "Content-Type": "application/json"}


def _fleet(method: str, path: str, body: dict | None = None, **kw):
    resp = _request(
        method,
        f"{KIBANA_URL}/api/fleet/{path.lstrip('/')}",
        headers=FLEET_HEADERS,
        data=json.dumps(body) if body is not None else None,
        **kw,
    )
    return _json_or_raise(resp, f"{method} fleet/{path}")


def list_package_policies(per_page: int = 200) -> list[dict]:
    return _fleet(
        "GET", "package_policies", params={"perPage": per_page, "page": 1}
    ).get("items", [])


def get_agent_policy(policy_id: str) -> dict:
    return _fleet("GET", f"agent_policies/{policy_id}").get("item", {})


def create_package_policy(policy_id: str, payload: dict) -> dict:
    """Create with a caller-chosen id, so git owns the identifier."""
    return _fleet("POST", "package_policies", {"id": policy_id, **payload})


def update_package_policy(policy_id: str, payload: dict) -> dict:
    # PUT replaces the policy wholesale; `id` is in the path, not the body.
    return _fleet("PUT", f"package_policies/{policy_id}", payload)


def delete_package_policy(policy_id: str) -> dict:
    return _fleet("POST", "package_policies/delete", {"packagePolicyIds": [policy_id]})


# -- elasticsearch --------------------------------------------------------
def es_get(path: str, **kw):
    resp = _request("GET", f"{ES_URL}/{path.lstrip('/')}", **kw)
    return _json_or_raise(resp, f"GET {path}")


def es_post(path: str, body: dict | None = None, **kw):
    resp = _request(
        "POST",
        f"{ES_URL}/{path.lstrip('/')}",
        data=json.dumps(body) if body is not None else None,
        **kw,
    )
    return _json_or_raise(resp, f"POST {path}")


def es_put(path: str, body: dict):
    resp = _request(
        "PUT", f"{ES_URL}/{path.lstrip('/')}", data=json.dumps(body)
    )
    return _json_or_raise(resp, f"PUT {path}")


def doc_count(index: str) -> int:
    try:
        return es_get(f"{index}/_count").get("count", 0)
    except KibanaError as exc:
        if "index_not_found" in str(exc):
            return -1
        raise


# -- misc -----------------------------------------------------------------
def die(message: str, code: int = 1):
    print(f"error: {message}", file=sys.stderr)
    raise SystemExit(code)
