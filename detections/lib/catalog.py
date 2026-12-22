"""
Catalog reader -- the Python mirror of terraform/modules/catalog.

The whole point of this module is that a detection rule must never hardcode a
log group name. The Terraform catalog module derives log group paths from
catalog/*.yaml; this derives the exact same paths from the exact same files.
A rule names a service and a stream, and the path is computed.

If the two ever disagree, `dac validate` fails loudly rather than silently
deploying a rule that watches a log group nobody writes to.

Keep the constants below in step with terraform/modules/catalog/main.tf.
"""

from __future__ import annotations

import os
from dataclasses import dataclass, field
from pathlib import Path

import yaml

# --- these three MUST match terraform/modules/catalog/main.tf -----------------
SERVICE_LOG_GROUP = "/honeynet/{env}/service/{service}/{stream}"
HOST_LOG_GROUP = "/honeynet/{env}/host/{host}/{stream}"
HOST_LOG_STREAMS = ["messages", "secure", "cloud-init", "docker", "audit"]
# -----------------------------------------------------------------------------

# The trail's own log group is created by the platform layer rather than the
# catalog module -- keep in step with terraform/layers/platform/cloudtrail.tf.
CLOUDTRAIL_LOG_GROUP = "/honeynet/{env}/cloudtrail"

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_ENV = os.environ.get("HONEYNET_ENV", "dev")


class CatalogError(RuntimeError):
    """Raised when a rule references something the catalog does not define."""


@dataclass(frozen=True)
class LogGroup:
    path: str
    kind: str  # "service-file" | "host"
    owner: str  # service name or host name
    stream: str
    fmt: str

    @property
    def reaches_cloudwatch(self) -> bool:
        return True


@dataclass
class Catalog:
    environment: str
    services: dict = field(default_factory=dict)
    hosts: dict = field(default_factory=dict)
    log_groups: dict = field(default_factory=dict)

    # -- loading ---------------------------------------------------------
    @classmethod
    def load(cls, root: Path | None = None, environment: str | None = None) -> "Catalog":
        root = root or REPO_ROOT
        env = environment or DEFAULT_ENV

        services = _read_yaml(root / "catalog" / "services.yaml").get("services") or {}
        hosts = _read_yaml(root / "catalog" / "hosts.yaml").get("hosts") or {}

        cat = cls(environment=env, services=services, hosts=hosts)
        cat.log_groups = cat._derive_log_groups()
        return cat

    def _derive_log_groups(self) -> dict:
        groups: dict[str, LogGroup] = {}

        # Service FILE logs only. Services with `logs: []` write to container
        # stdout, which the catalog deliberately leaves on Docker's json-file
        # driver -- it never reaches CloudWatch. See main.tf's NOTE block.
        for sname, svc in self.services.items():
            for entry in (svc.get("logs") or []):
                lg = LogGroup(
                    path=SERVICE_LOG_GROUP.format(
                        env=self.environment, service=sname, stream=entry["name"]
                    ),
                    kind="service-file",
                    owner=sname,
                    stream=entry["name"],
                    fmt=entry.get("format", "raw"),
                )
                groups[f"service:{sname}/{entry['name']}"] = lg

        # Host OS logs exist for EVERY host, enabled or not.
        for hname in self.hosts:
            for stream in HOST_LOG_STREAMS:
                lg = LogGroup(
                    path=HOST_LOG_GROUP.format(
                        env=self.environment, host=hname, stream=stream
                    ),
                    kind="host",
                    owner=hname,
                    stream=stream,
                    fmt="syslog",
                )
                groups[f"host:{hname}/{stream}"] = lg

        return groups

    # -- lookup ----------------------------------------------------------
    def service_log_group(self, service: str, stream: str) -> str:
        if service not in self.services:
            raise CatalogError(
                f"unknown service {service!r}; catalog defines: "
                f"{', '.join(sorted(self.services))}"
            )
        key = f"service:{service}/{stream}"
        if key not in self.log_groups:
            declared = [
                entry["name"] for entry in (self.services[service].get("logs") or [])
            ]
            if not declared:
                raise CatalogError(
                    f"service {service!r} declares no file logs, so it has no "
                    f"CloudWatch log group. Its output goes to container stdout "
                    f"(Docker json-file driver) and is collected by the external "
                    f"forwarder, not by CloudWatch. A CloudWatch rule against it "
                    f"can never fire."
                )
            raise CatalogError(
                f"service {service!r} has no stream {stream!r}; "
                f"declared streams: {', '.join(declared)}"
            )
        return self.log_groups[key].path

    def host_log_group(self, host: str, stream: str) -> str:
        if host not in self.hosts:
            raise CatalogError(
                f"unknown host {host!r}; catalog defines: "
                f"{', '.join(sorted(self.hosts))}"
            )
        if stream not in HOST_LOG_STREAMS:
            raise CatalogError(
                f"unknown host stream {stream!r}; "
                f"valid: {', '.join(HOST_LOG_STREAMS)}"
            )
        return self.log_groups[f"host:{host}/{stream}"].path

    def format_of(self, service: str, stream: str) -> str:
        return self.log_groups[f"service:{service}/{stream}"].fmt

    # -- subscriptions ---------------------------------------------------
    # Rules resolve one concrete log group. Fleet subscribes to CloudWatch by
    # *prefix*, so the prefix is sliced off the same template the concrete
    # paths come from. Writing it out a second time is how a Fleet input
    # silently stops covering the groups the rules read.
    def service_log_group_prefix(self) -> str:
        return _prefix_before(SERVICE_LOG_GROUP, "service", self.environment)

    def host_log_group_prefix(self) -> str:
        return _prefix_before(HOST_LOG_GROUP, "host", self.environment)

    def cloudtrail_log_group(self) -> str:
        return CLOUDTRAIL_LOG_GROUP.format(env=self.environment)

    # -- reporting -------------------------------------------------------
    def stdout_only_services(self) -> list[str]:
        """Services whose telemetry never reaches CloudWatch."""
        return sorted(
            name
            for name, svc in self.services.items()
            if not (svc.get("logs") or [])
        )

    def all_paths(self) -> list[str]:
        return sorted(lg.path for lg in self.log_groups.values())


def _prefix_before(template: str, placeholder: str, env: str) -> str:
    """The leading literal of a log group template, with {env} resolved.

    _prefix_before(SERVICE_LOG_GROUP, "service", "dev") -> /honeynet/dev/service/
    """
    head, sep, _ = template.partition("{" + placeholder + "}")
    if not sep:
        raise CatalogError(
            f"template {template!r} has no {{{placeholder}}} placeholder"
        )
    return head.format(env=env)


def _read_yaml(path: Path) -> dict:
    if not path.exists():
        raise CatalogError(f"catalog file missing: {path}")
    with path.open("r", encoding="utf-8") as fh:
        return yaml.safe_load(fh) or {}
