"""Check project declarations against catalog, platform, CDC and access contracts."""

from collections import Counter

from socgen.lib.catalog import catalog_implementation
from socgen.lib.project import platform_profile_validator
from socgen.lib.project.allocation_lock import reject_input
from socgen.lib.project.project_model import ProjectInputs
from socgen.lib.project.project_providers import (
    provider_role_bindings,
    resolved_clock_domain,
    selected_implementation,
)
from socgen.lib.support import difference, dig, intersection


def validate_boot_contract(base: dict) -> None:
    executable = [region for region in base["regions"] if dig(region, "attributes", "executable")]
    if len(executable) != 1:
        reject_input(
            "schema-2 base profile must provide exactly one executable boot-memory target template",
            code="SOCGEN-E426",
        )


def validate_memory_catalog(project: dict, entries: dict) -> None:
    for name, memory in project["memories"].items():
        entry = entries.get(memory["type"])
        if entry is None:
            reject_input(
                f"memory {name} references unknown Catalog type {memory.get('type')}",
                code="SOCGEN-E422",
            )
        if not (entry["kind"] == "memory" and entry["region"]["kind"] == "memory"):
            reject_input(
                f"memory {name} Catalog type {memory.get('type')} is not a memory",
                code="SOCGEN-E422",
            )
        if "axi4" not in entry["interface"]["protocols"]:
            reject_input(
                f"memory {name} Catalog type {memory.get('type')} does not provide AXI4",
                code="SOCGEN-E422",
            )
        if memory["role"] == "boot" and (not entry["region"].get("executable")):
            reject_input(
                f"boot memory {name} Catalog type {memory.get('type')} is not executable",
                code="SOCGEN-E422",
            )
        catalog_implementation.select(entry, memory["provider_variant"])


def validate_instances(inputs: ProjectInputs) -> tuple[dict[str, dict], dict]:
    project, entries = inputs.project, inputs.entries
    counts = Counter()
    enabled_entries = {}
    implementations = {}
    claimed_names = set(project["peripherals"])
    for name, instance in project["peripherals"].items():
        type_ = instance["type"]
        entry = entries.get(type_)
        if entry is None:
            reject_input(f"peripheral {name} has unknown Catalog type {type_}", code="SOCGEN-E422")
        if instance["enabled"]:
            counts[type_] += 1
            enabled_entries[name] = entry
        protocol = instance.get("protocol", entry["interface"]["default_protocol"])
        if protocol not in entry["interface"]["protocols"]:
            reject_input(
                f"peripheral {name} protocol {protocol} is not supported by {type_}",
                code="SOCGEN-E422",
            )
        irq_role = entry["interrupts"]["role"]
        irq_mode = instance["irq"]["mode"]
        if irq_role == "plic_source":
            if irq_mode == "none" and not entry["interrupts"].get("optional"):
                reject_input(f"peripheral {name} requires a PLIC source", code="SOCGEN-E421")
        elif irq_mode != "none":
            reject_input(
                f"peripheral {name} interrupt role {irq_role} cannot allocate a PLIC source",
                code="SOCGEN-E421",
            )
        if instance.get("island") and protocol not in ["apb3", "apb4"]:
            reject_input(
                f"peripheral {name} uses an island but protocol {protocol} is not APB",
                code="SOCGEN-E425",
            )
        if not instance.get("island") and protocol in ["apb3", "apb4"]:
            reject_input(
                f"peripheral {name} protocol {protocol} requires an island", code="SOCGEN-E425"
            )
        aliases = instance.get("aliases", [])
        if aliases:
            address = entry["address"]
            if not (address["aliases"] and address["discrete_windows"]):
                reject_input(
                    f"peripheral {name} type {type_} does not support discrete alias windows",
                    code="SOCGEN-E425",
                )
        for alias_entry in aliases:
            alias_name = alias_entry["name"]
            if alias_name in claimed_names:
                reject_input(
                    f"alias {alias_name} conflicts with another peripheral or alias",
                    code="SOCGEN-E425",
                )
            claimed_names.add(alias_name)
        validate_parameters(name, instance["parameters"], entry["parameters"])
        implementations[name] = selected_implementation(instance, entry, inputs.bundles)
        validate_role_overrides(name, instance, entry, inputs.canonical["clock_domains"], project)
        validate_connection_overrides(name, instance, entry, project["peripherals"], entries)
    for type_, entry in entries.items():
        count = counts[type_]
        contract = entry["instances"]
        if count < contract["min"]:
            reject_input(
                f"Catalog type {type_} requires at least {contract.get('min')} instances",
                code="SOCGEN-E422",
            )
        if count > contract["max"]:
            reject_input(
                f"Catalog type {type_} supports at most {contract.get('max')} instances",
                code="SOCGEN-E422",
            )
    enabled_types = set(counts)
    for name, entry in enabled_entries.items():
        missing = difference(entry["dependencies"], enabled_types)
        if missing:
            reject_input(
                f"peripheral {name} is missing Catalog dependencies: {','.join(missing)}",
                code="SOCGEN-E422",
            )
        conflicts = intersection(entry["conflicts"], enabled_types)
        if conflicts:
            reject_input(
                f"peripheral {name} conflicts with enabled Catalog types: {','.join(conflicts)}",
                code="SOCGEN-E422",
            )
    has_plic = any(
        "interrupt_controller" in entry["system_roles"] for entry in enabled_entries.values()
    )
    plic_sources = sorted(
        name
        for name, entry in enabled_entries.items()
        if entry["interrupts"]["role"] == "plic_source"
    )
    if plic_sources and not has_plic:
        reject_input(
            f"PLIC source peripherals require an enabled plic: {','.join(plic_sources)}",
            code="SOCGEN-E421",
        )
    validate_cdc_policies(project, enabled_entries)
    roles = platform_profile_validator.validate(
        project=project, enabled_entries=enabled_entries, profile=inputs.platform
    )
    return implementations, roles


def validate_cdc_policies(project: dict, enabled_entries: dict) -> None:
    fabric_domain = "fabric"
    for name, instance in project["peripherals"].items():
        if not instance["enabled"]:
            continue
        entry = enabled_entries[name]
        domain = resolved_clock_domain(instance, entry, project)
        island = instance.get("island") and project["islands"][instance["island"]]
        if island:
            policy = island["cdc"]
        else:
            policy = project["system"]["default_cdc_policy"]
        capability = entry["clocking"]["target_local_cdc"]
        if domain != fabric_domain and policy == "direct":
            reject_input(
                f"peripheral {name} crosses {fabric_domain}->{domain} but CDC policy is direct",
                code="SOCGEN-E427",
            )
        if domain != fabric_domain and capability == "unsupported":
            reject_input(
                f"peripheral {name} crosses {fabric_domain}->{domain} but its Catalog entry forbids target-local CDC",
                code="SOCGEN-E427",
            )
        if capability == "required" and policy == "direct":
            reject_input(
                f"peripheral {name} requires target-local CDC but CDC policy is direct",
                code="SOCGEN-E427",
            )


def validate_role_overrides(
    name: str, instance: dict, entry: dict, declared_domains: dict, project: dict
) -> None:
    instance_domain = resolved_clock_domain(instance, entry, project)
    for kind in ["clock", "reset"]:
        overrides = instance.get(f"{kind}_bindings", {})
        roles = catalog_implementation.contract(entry)["adapter_contract"][f"{kind}_roles"]
        unknown = difference(list(overrides.keys()), roles)
        if unknown:
            reject_input(
                f"peripheral {name} has unknown {kind} roles: {','.join(unknown)}",
                code="SOCGEN-E427",
            )
        effective = provider_role_bindings(instance, entry, kind, instance_domain)
        missing = difference(list(effective.values()), declared_domains)
        if missing:
            reject_input(
                f"peripheral {name} {kind} bindings reference undeclared domains: {','.join(missing)}",
                code="SOCGEN-E427",
            )
    if not (instance.get("island") and dig(instance, "clock_bindings", "bus")):
        return
    island_domain = project["islands"][instance["island"]]["clock_domain"]
    if dig(instance, "clock_bindings", "bus") != island_domain:
        reject_input(
            f"peripheral {name} bus clock override must match its island domain {island_domain}",
            code="SOCGEN-E427",
        )


def validate_connection_overrides(
    name: str, instance: dict, entry: dict, all_instances: dict, entries: dict
) -> None:
    overrides = instance.get("connections", {})
    defaults = {
        connection["from"]: connection
        for connection in dig(
            catalog_implementation.contract(entry), "adapter_contract", "default_connections"
        )
    }
    unknown = difference(list(overrides.keys()), list(defaults.keys()))
    if unknown:
        reject_input(
            f"peripheral {name} has unknown connection endpoints: {','.join(unknown)}",
            code="SOCGEN-E422",
        )
    for endpoint, reference in overrides.items():
        (peer_name, peer_endpoint) = reference.split(".", 1)
        peer = all_instances.get(peer_name)
        if not (peer and peer["enabled"]):
            reject_input(
                f"peripheral {name}.{endpoint} references missing or disabled peer {peer_name}",
                code="SOCGEN-E422",
            )
        contract = defaults[endpoint]
        if peer["type"] != contract["to_type"]:
            reject_input(
                f"peripheral {name}.{endpoint} requires peer type {contract.get('to_type')}",
                code="SOCGEN-E422",
            )
        if peer_endpoint != contract["to"]:
            reject_input(
                f"peripheral {name}.{endpoint} requires peer endpoint {contract.get('to')}",
                code="SOCGEN-E422",
            )
        if peer["type"] not in entries:
            reject_input(
                f"peripheral {name}.{endpoint} references unknown Catalog peer type",
                code="SOCGEN-E422",
            )


def validate_parameters(name: str, supplied: dict, contracts: dict) -> None:
    unknown = difference(list(supplied.keys()), list(contracts.keys()))
    if unknown:
        reject_input(
            f"peripheral {name} has unknown parameters: {','.join(unknown)}",
            code="SOCGEN-E422",
        )
    for parameter, value in supplied.items():
        contract = contracts[parameter]
        if not contract["user_visible"]:
            reject_input(
                f"peripheral {name}.{parameter} is not user configurable",
                code="SOCGEN-E422",
            )
        if contract["type"] == "bool":
            if not isinstance(value, bool):
                reject_input(f"peripheral {name}.{parameter} must be boolean", code="SOCGEN-E422")
        elif contract["type"] == "integer":
            if not (type(value) is int and contract["min"] <= value <= contract["max"]):
                reject_input(f"peripheral {name}.{parameter} is out of range", code="SOCGEN-E422")
        elif contract["type"] == "enum":
            if value not in contract["values"]:
                reject_input(f"peripheral {name}.{parameter} is unsupported", code="SOCGEN-E422")


def validate_access(enabled: dict, masters: list[str]) -> None:
    for name, instance in enabled.items():
        unknown = difference(instance["access"], masters)
        if unknown:
            reject_input(
                f"peripheral {name} ACL references unknown masters: {','.join(unknown)}",
                code="SOCGEN-E423",
            )
        for alias_entry in instance.get("aliases", []):
            alias_unknown = difference(alias_entry["access"], masters)
            if alias_unknown:
                reject_input(
                    f"alias {alias_entry['name']} ACL references unknown masters: {','.join(alias_unknown)}",
                    code="SOCGEN-E423",
                )
