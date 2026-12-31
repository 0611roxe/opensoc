"""Resolve implementation variants, domain bindings and provider sideband connections."""

from collections import defaultdict
from copy import deepcopy

from socgen.lib.catalog import (
    catalog_implementation,
    software_provider_registry,
    source_bundle_loader,
)
from socgen.lib.project import system_identity
from socgen.lib.project.allocation_lock import reject_input
from socgen.lib.project.project_model import ProjectInputs


def selected_implementation(instance: dict, entry: dict, bundles: dict) -> dict:
    requested = instance.get("provider_variant")
    contract = catalog_implementation.contract(entry)
    if requested and requested not in contract["variants"]:
        reject_input(
            f"peripheral {instance['type']} has unknown provider_variant {requested}",
            code="SOCGEN-E422",
        )
    selected = catalog_implementation.select(entry, requested)
    bundle = selected["source_bundle"]
    return {
        "name": selected["name"],
        "provider": selected["providers"].get("rtl"),
        "providers": selected["providers"],
        "manifest": source_bundle_loader.manifest(bundles, bundle),
        "source_bundle": bundle,
        "adapter_contract": contract["adapter_contract"],
        "software_adapter": contract["software_adapter"],
    }


def provider_manifests(inputs: ProjectInputs, implementations: dict[str, dict]) -> list[str]:
    paths = [implementations[name]["manifest"] for name in sorted(inputs.enabled)]
    for name, memory in sorted(inputs.canonical["memories"].items()):
        if memory["role"] == "boot":
            entry = inputs.entries[memory["type"]]
            paths.append(selected_implementation(memory, entry, inputs.bundles)["manifest"])
    if inputs.core:
        paths.extend(inputs.core["manifests"])
    return list(dict.fromkeys(path for path in paths if path))


def provider_sideband_links(inputs: ProjectInputs) -> list[dict]:
    by_type = defaultdict(list)
    for name, instance in inputs.enabled.items():
        by_type[instance["type"]].append(name)
    links = []
    for name, source in sorted(inputs.enabled.items()):
        entry = inputs.entries[source["type"]]
        contract = catalog_implementation.contract(entry)["adapter_contract"]
        overrides = source.get("connections", {})
        for connection in contract["default_connections"]:
            endpoint = f"{name}.{connection['from']}"
            destination = overrides.get(connection["from"])
            if destination is None:
                peers = by_type[connection["to_type"]]
                if not peers:
                    continue
                if len(peers) != 1:
                    reject_input(
                        f"sideband {endpoint} has ambiguous peer type {connection['to_type']}",
                        code="SOCGEN-E422",
                    )
                destination = f"{peers[0]}.{connection['to']}"
            link = {"kind": connection["kind"], "from": endpoint, "to": destination, "cdc": "auto"}
            if link in links:
                reject_input("resolved sideband links contain duplicates", code="SOCGEN-E422")
            links.append(link)
    return links


def resolved_clock_domain(instance: dict, entry: dict, project: dict) -> str:
    bus = instance.get("clock_bindings", {}).get("bus")
    if bus is not None:
        return bus
    if "clock_domain" in instance:
        return instance["clock_domain"]
    if instance.get("island"):
        return project["islands"][instance["island"]]["clock_domain"]
    return entry["clocking"]["allowed_domains"][0]


def provider_role_bindings(instance: dict, entry: dict, kind: str, domain: str) -> dict:
    adapter = catalog_implementation.contract(entry)["adapter_contract"]
    defaults = adapter[f"{kind}_defaults"]
    bindings = {
        role: domain if defaults[role] == "instance" else defaults[role]
        for role in adapter[f"{kind}_roles"]
    }
    bindings.update(instance.get(f"{kind}_bindings", {}))
    return bindings


def provider_instances(
    inputs: ProjectInputs,
    implementations: dict[str, dict],
    config: dict,
    addresses: dict,
    interrupts: list[dict],
) -> list[dict]:
    peripherals = {entry["name"]: entry for entry in config["peripherals"]}
    sources = defaultdict(list)
    for irq in interrupts:
        sources[irq["owner"]].append(irq["source"])
    result = []
    for name, instance in sorted(inputs.enabled.items()):
        entry = inputs.entries[instance["type"]]
        implementation = implementations[name]
        software = implementation["software_adapter"]
        island = instance.get("island")
        domain = resolved_clock_domain(instance, entry, inputs.project)
        parameters = {
            parameter: instance["parameters"].get(parameter, contract["default"])
            for parameter, contract in entry["parameters"].items()
        }
        manifest = implementation["manifest"]
        record = {
            "name": name,
            "type": instance["type"],
            "provider": implementation["provider"],
            "provider_variant": implementation["name"],
            "target": island or name,
            "protocol": instance.get("protocol", entry["interface"]["default_protocol"]),
            "clock_domain": domain,
            "base": addresses[name]["base"],
            "size": addresses[name]["size"],
            "parameters": parameters,
            "binding": deepcopy(implementation["adapter_contract"]),
            "providers": {**implementation["providers"], "software": software},
            "software_binding": software_provider_registry.fetch(software),
            "software_adapter": software,
            "source_bundle": implementation["source_bundle"],
            "provider_manifests": {"rtl": manifest} if manifest else {},
            "clock_bindings": provider_role_bindings(instance, entry, "clock", domain),
            "reset_bindings": provider_role_bindings(instance, entry, "reset", domain),
            "connections": deepcopy(instance.get("connections", {})),
            "irq_sources": sources[name],
        }
        if island:
            record["island"] = island
            record["local_index"] = config["islands"][island]["peripherals"].index(name)
        if peripherals.get(name, {}).get("aliases"):
            record["aliases"] = deepcopy(peripherals[name]["aliases"])
        result.append(record)
    return result


def bind_identity(inputs: ProjectInputs, config: dict, instances: list[dict], roles: dict) -> dict:
    identity = system_identity.build(
        project=inputs.canonical, model=config, provider_instances=instances, system_roles=roles
    )
    for instance in instances:
        if instance["name"] == identity["instance"]:
            instance["parameters"].update(system_identity.parameters(identity))
            return identity
    reject_input("resolved system_identity provider instance is missing", code="SOCGEN-E429")
