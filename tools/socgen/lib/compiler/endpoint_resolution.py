"""Parse ordered endpoints and match their protocol and capability contracts."""

from collections import defaultdict
from dataclasses import dataclass
from typing import Literal

from socgen.lib.compiler.config_values import (
    Fabric,
    array_value,
    fail_config,
    integer,
    map_value,
    name_value,
)
from socgen.lib.compiler.schema_validator import FABRIC_BACKENDS
from socgen.lib.planning import capability_planner
from socgen.lib.project import resource_allocator
from socgen.lib.support import freeze, stringify


@dataclass(frozen=True, kw_only=True)
class Endpoint:
    """Bus properties used by planners, plus the original indexed record for serialization."""

    name: str
    direction: Literal["ingress", "target"]
    protocol: str
    data_width: int
    id_width: int
    clock_domain: str
    reset_owner: str
    force_cdc: bool
    record: dict

    @classmethod
    def parse(
        cls, name: str, entry: dict, direction: Literal["ingress", "target"], domains: dict
    ) -> "Endpoint":
        master = direction == "ingress"
        kind = "master" if master else "target"
        label = f"{kind} {name}"
        protocol = stringify(entry.get("protocol"))
        protocols = ("axi4", "ahb_lite") if master else ("axi4", "ahb_lite", "apb3", "apb4")
        if protocol not in protocols:
            fail_config(f"{label} has unsupported protocol {protocol}")
        width = integer(entry.get("data_width"), f"{label}.data_width")
        if width not in (32, 64):
            fail_config(f"{label} has invalid data width")
        if not master and protocol != "axi4" and width != 32:
            fail_config(f"{label}: {protocol} must be 32-bit")
        id_width = integer(entry.get("id_width", None if master else 0), f"{label}.id_width")
        if id_width < 0:
            fail_config(f"{label} has invalid id width")
        domain = stringify(entry.get("clock_domain"))
        if not domain:
            fail_config(f"{label} is missing clock_domain")
        if domain not in domains:
            fail_config(f"unknown clock_domain {domain}")
        return cls(
            name=name,
            direction=direction,
            protocol=protocol,
            data_width=width,
            id_width=id_width,
            clock_domain=domain,
            force_cdc=entry.get("cdc") is True,
            reset_owner=stringify(domains[domain].get("source", "soc")),
            record=freeze(entry),
        )

    def planner_input(self) -> dict:
        return {
            "name": self.name,
            "direction": self.direction,
            "protocol": self.protocol,
            "data_width": self.data_width,
            "id_width": self.id_width,
            "clock_domain": self.clock_domain,
            "reset_owner": self.reset_owner,
            "force_cdc": self.force_cdc,
        }


@dataclass(frozen=True, kw_only=True)
class Endpoints:
    masters: dict[str, Endpoint]
    targets: dict[str, Endpoint]
    clock_domains: dict[str, dict]

    @property
    def master_records(self) -> list[dict]:
        return [master.record for master in self.masters.values()]

    @property
    def target_records(self) -> dict[str, dict]:
        return {name: target.record for name, target in self.targets.items()}


def resolve_endpoints(config: dict, fabric: Fabric, backend: str) -> Endpoints:
    domains = map_value(config.get("clock_domains"), "clock_domains")
    for name, domain in domains.items():
        map_value(domain, f"clock_domain {name}")
        for field in ("clock", "reset"):
            if not stringify(domain.get(field)):
                fail_config(f"clock_domain {name} is missing {field}")
    if backend in FABRIC_BACKENDS and fabric.clock_domain not in domains:
        fail_config(f"fabric refers to unknown clock_domain {fabric.clock_domain}")

    masters = {}
    for entry in resource_allocator.array(config.get("masters"), label="masters"):
        name = name_value(entry["name"], "master.name")
        masters[name] = Endpoint.parse(name, entry, "ingress", domains)
    if not masters:
        fail_config("at least one master is required")
    targets = {}
    for name, entry in resource_allocator.mapping(config.get("targets"), label="targets").items():
        name_value(name, "target.name")
        targets[name] = Endpoint.parse(name, entry, "target", domains)
    if not targets:
        fail_config("at least one target is required")
    return Endpoints(
        masters=freeze(masters), targets=freeze(targets), clock_domains=freeze(domains)
    )


@dataclass(frozen=True)
class TargetProvider:
    name: str
    capabilities: dict


def _match_provider(
    target: Endpoint, explicit: tuple[str, dict] | None, classes: dict, backend: str
) -> TargetProvider:
    """Explicit bindings own the port. A named class can supply missing capabilities."""
    label = f"target {target.name}"
    source, binding = explicit if explicit is not None else ("", {})
    capabilities = binding.get("capabilities")
    if capabilities is None and "provider_class" in target.record:
        requested = name_value(target.record["provider_class"], f"{label}.provider_class")
        matches = classes.get(requested, [])
        if not matches:
            fail_config(f"{label} provider class {requested} is undefined")
        if len(matches) != 1:
            fail_config(f"{label} provider class {requested} is ambiguous")
        manifest, provider = matches[0]
        if target.protocol not in provider["protocols"]:
            fail_config(f"{label} protocol is unsupported by provider class {requested}")
        if target.data_width not in provider["data_widths"]:
            fail_config(f"{label} width is unsupported by provider class {requested}")
        source = f"{source}+" if source else ""
        source += f"{manifest}:{requested}"
        capabilities = provider["capabilities"]
    if not source:
        fail_config(f"{backend} {label} has no IP manifest provider")
    if explicit is not None:
        for field, value, description in (
            ("protocol", target.protocol, "protocol"),
            ("data_width", target.data_width, "width"),
            ("clock_domain", target.clock_domain, "clock domain"),
        ):
            if binding.get(field) != value:
                fail_config(f"{label} {description} mismatches IP manifest {source}")
    if capabilities is None:
        fail_config(f"{label} provider {source} lacks capability contract")
    return TargetProvider(source, freeze(capabilities))


def _check_capabilities(target: Endpoint, provider: TargetProvider, modes: list[str]) -> None:
    label = f"target {target.name}"
    source = provider.name
    capabilities = provider.capabilities
    requested = capability_planner.endpoint_capabilities(
        {
            **target.planner_input(),
            "isolation": target.record.get("isolation") is True,
            "transaction": map_value(target.record.get("transaction", {}), f"{label}.transaction"),
        }
    )
    if target.id_width not in capabilities["id_widths"]:
        fail_config(f"{label} ID width is unsupported by provider {source}")
    bursts = array_value(requested["burst_types"], f"{label}.transaction.burst_types")
    missing = [burst for burst in bursts if burst not in capabilities["burst_types"]]
    if missing:
        fail_config(
            f"{label} burst types are unsupported by provider {source}: {','.join(map(str, missing))}"
        )
    for key, description in (
        ("max_burst_length", "burst length"),
        ("max_outstanding", "outstanding"),
    ):
        limit = integer(requested[key], f"{label}.transaction.{key}")
        if limit < 1:
            fail_config(f"{label}.transaction.{key} must be positive")
        if limit > capabilities[key]:
            fail_config(f"{label} {description} exceeds provider {source}")
    if requested["ordering"] != capabilities["ordering"]:
        fail_config(f"{label} ordering mismatches provider {source}")
    if requested["posted_write"] and not capabilities["posted_write"]:
        fail_config(f"{label} posted write is unsupported by provider {source}")
    if requested["response"] != capabilities["response"]:
        fail_config(f"{label} response semantics mismatch provider {source}")
    if requested["reset_owner"] != capabilities["reset_owner"]:
        fail_config(f"{label} reset owner mismatches provider {source}")
    if requested["isolation"] and not capabilities["isolation"]:
        fail_config(f"{label} isolation is unsupported by provider {source}")
    missing_modes = [mode for mode in modes if mode not in capabilities["modes"]]
    if missing_modes:
        fail_config(f"{label} provider {source} lacks modes: {','.join(missing_modes)}")


def bind_target_providers(
    targets: dict[str, Endpoint], manifests: list[dict], modes: list[str], backend: str
) -> dict[str, TargetProvider]:
    bindings = {}
    classes = defaultdict(list)
    for manifest in manifests:
        source = manifest["name"]
        for binding in manifest["target_bindings"]:
            name = binding["target"]
            if name not in targets:
                fail_config(f"IP manifest {source} binds undefined target {name}")
            if name in bindings:
                fail_config(f"target {name} has multiple IP manifest providers")
            bindings[name] = (source, binding)
        for provider in manifest.get("provider_classes", []):
            classes[provider["name"]].append((source, provider))

    providers = {}
    for name, target in targets.items():
        provider = _match_provider(target, bindings.get(name), classes, backend)
        _check_capabilities(target, provider, modes)
        providers[name] = provider
    return providers
