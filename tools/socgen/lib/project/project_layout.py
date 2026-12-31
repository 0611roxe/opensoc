"""Build the fabric model from validated project inputs and allocated windows."""

from collections import defaultdict
from copy import deepcopy

from socgen.lib.catalog import capabilities
from socgen.lib.project.allocation_lock import reject_input
from socgen.lib.project.project_allocation import (
    Allocations,
    allocate_addresses,
    allocate_interrupts,
    assign_array_indices,
    assign_indices,
    stable_order,
)
from socgen.lib.project.project_contracts import validate_access
from socgen.lib.project.project_model import ProjectInputs
from socgen.lib.project.project_providers import resolved_clock_domain


def configure_masters(inputs: ProjectInputs, masters: list[dict]) -> list[dict]:
    for name, instance in sorted(inputs.enabled.items()):
        initiator = inputs.entries[instance["type"]].get("initiator")
        if not initiator:
            continue
        masters.append(
            {
                "name": f"{name}{initiator['name_suffix']}",
                "protocol": initiator["protocol"],
                "data_width": initiator["data_width"],
                "id_width": initiator["id_width"],
                "clock_domain": initiator["clock_domain"],
                "security": initiator["security"],
            }
        )
    if inputs.core:
        core = next((master for master in masters if master["name"] == "core"), None)
        if core is None:
            reject_input("selected base has no core master", code="SOCGEN-E423")
        core["data_width"] = inputs.system["fabric_data_width"]
        core["id_width"] = inputs.system["fabric_id_width"]
        core["clock_domain"] = inputs.canonical["cpu"]["clock_domain"]
        if inputs.core["manifests"]:
            core["implementation"] = inputs.core["provider"]
    ordered = assign_array_indices(masters, inputs.previous["indices"].get("masters"))
    validate_access(inputs.enabled, [master["name"] for master in ordered])
    return ordered


def configure_boot(inputs: ProjectInputs, config: dict) -> None:
    boot = next(
        memory for memory in inputs.canonical["memories"].values() if memory["role"] == "boot"
    )
    region = next(
        (item for item in config["regions"] if item.get("attributes", {}).get("executable")), None
    )
    if region is None:
        reject_input(
            "schema-2 boot memory target is absent from the project base", code="SOCGEN-E426"
        )
    region["start"] = boot["address"]["value"]
    region["end"] = region["start"] + boot["size"]
    region["access"] = boot["access"]
    region["attributes"]["cacheable"] = boot["cacheable"]
    target = config["targets"][region["target"]]
    target["data_width"] = inputs.system["fabric_data_width"]
    target["id_width"] = config["fabric"]["target_id_width"]
    target["clock_domain"] = boot["clock_domain"]


def base_config(inputs: ProjectInputs, manifests: list[str]) -> dict:
    config = deepcopy(inputs.base.config)
    for field in ("base_config", "reference_map", "bridges", "paths"):
        config.pop(field, None)
    config.update(
        schema=2, name=inputs.project["name"], backend="typed_fabric", path_planning="capability"
    )
    if not config.get("adapter_catalog"):
        config["adapter_catalog"] = "soc/ip/adapters/ocn_adapter_catalog.yaml"
    config["provider_modes"] = ["simulation"]
    config["ip_manifests"].extend(manifests)
    config["platform"] = None
    config["features"] = deepcopy(inputs.canonical.get("features", config.get("features", {})))
    config["software"]["image_base"] = inputs.canonical["software"]["image_base"]
    masters = configure_masters(inputs, config["masters"])
    config["fabric"].update(
        data_width=inputs.system["fabric_data_width"],
        address_width=inputs.system["address_width"],
        local_id_width=inputs.system["fabric_id_width"],
        target_id_width=inputs.system["fabric_id_width"] + (len(masters) - 1).bit_length(),
    )
    config["clock_domains"] = {
        name: {
            "clock": domain["clock_port"],
            "reset": domain["reset_port"],
            "source": "external",
            "reset_active": domain["reset_active"],
        }
        for name, domain in inputs.canonical["clock_domains"].items()
    }
    config["masters"] = masters
    managed = inputs.project["peripherals"]
    for key in ("regions", "peripherals"):
        config[key] = [item for item in config.get(key, []) if item["name"] not in managed]
    config["interrupts"] = [
        irq
        for irq in config.get("interrupts", [])
        if irq.get("owner") not in managed and irq.get("name") not in managed
    ]
    configure_boot(inputs, config)
    return config


def island_target(island: dict) -> dict:
    protocol = island["protocol"]
    return {
        "protocol": protocol,
        "data_width": 32,
        "id_width": 0,
        "clock_domain": island["clock_domain"],
        "provider_class": "typed_apb3_registers" if protocol == "apb3" else "typed_apb4_registers",
        "cdc": island["cdc"] == "target_local",
    }


def address_window(name: str, access: list[str], addresses: dict) -> dict:
    allocation = addresses[name]
    return {"name": name, "start": allocation["base"], "end": allocation["end"], "access": access}


def connect_targets(inputs: ProjectInputs, config: dict, addresses: dict) -> None:
    indices = inputs.previous["indices"]
    islands = inputs.project["islands"]
    targets = config["targets"]
    for name in inputs.project["peripherals"]:
        targets.pop(name, None)
    base_islands = config.setdefault("islands", {})
    for name in islands:
        base_islands.pop(name, None)
        targets.pop(name, None)

    members = defaultdict(list)
    spans = defaultdict(list)
    for name, instance in sorted(inputs.enabled.items()):
        entry = inputs.entries[instance["type"]]
        primary = address_window(name, instance["access"], addresses)
        aliases = [
            address_window(alias["name"], alias["access"], addresses)
            for alias in instance.get("aliases", [])
        ]
        island = instance.get("island")
        if island:
            targets[island] = island_target(islands[island])
            members[island].append(name)
            config["peripherals"].append(
                {
                    "name": name,
                    "island": island,
                    "start": primary["start"],
                    "end": primary["end"],
                    "aliases": aliases,
                    "irq": 0,
                }
            )
        else:
            targets[name] = capabilities.direct_target(
                entry=entry,
                protocol=instance.get("protocol", entry["interface"]["default_protocol"]),
                clock_domain=resolved_clock_domain(instance, entry, inputs.project),
                fabric_data_width=config["fabric"]["data_width"],
                target_id_width=config["fabric"]["target_id_width"],
            )
        attributes = capabilities.region_attributes(entry)
        if entry["kind"] == "memory" and "cacheable" in instance:
            attributes = {**attributes, "cacheable": instance["cacheable"]}
        for window in [primary, *aliases]:
            config["regions"].append(
                {
                    "name": window["name"],
                    "target": island or name,
                    "start": window["start"],
                    "end": window["end"],
                    "access": window["access"],
                    "attributes": attributes
                    if window is primary
                    else {**attributes, "alias_of": name},
                }
            )
            if island:
                spans[island].append({"start": window["start"], "end": window["end"]})
    config["targets"] = assign_indices(targets, indices.get("targets"))
    config["regions"] = assign_array_indices(config["regions"], indices.get("regions"))
    previous_members = indices.get("island_peripherals", {})
    if not isinstance(previous_members, dict):
        reject_input("allocation lock island_peripherals must be a map")
    for name, names in members.items():
        island = islands[name]
        prior = previous_members.get(name)
        base_islands[name] = {
            "protocol": island["protocol"],
            "target": name,
            "clock_domain": island["clock_domain"],
            "peripherals": stable_order(names, prior),
            "windows": sorted(spans[name], key=lambda span: span["start"]),
        }


def interrupt_routes(inputs: ProjectInputs, allocations: dict) -> list[dict]:
    routes = []
    for name, instance in sorted(inputs.enabled.items()):
        entry = inputs.entries[instance["type"]]
        if entry["interrupts"]["role"] != "plic_source":
            continue
        domain = resolved_clock_domain(instance, entry, inputs.project)
        for index in range(entry["interrupts"]["count"]):
            key = name if index == 0 else f"{name}:{index}"
            routes.append(
                {
                    "name": key.replace(":", "_"),
                    "source": allocations[key]["source"],
                    "owner": name,
                    "clock_domain": domain,
                    "plic_target": "machine_external",
                    "sync_chain": ["source_sync", "plic_gateway", "target_sync"],
                }
            )
    return routes


def allocate_and_connect(inputs: ProjectInputs, config: dict) -> tuple[Allocations, list[dict]]:
    resources = Allocations(
        allocate_addresses(inputs, config["regions"]),
        allocate_interrupts(inputs, config["interrupts"]),
    )
    connect_targets(inputs, config, resources.addresses["allocations"])
    routes = interrupt_routes(inputs, resources.interrupts["allocations"])
    config["interrupts"].extend(routes)
    return resources, routes
