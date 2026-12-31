"""Turn project and catalog entries into resource requests and stable fabric indices."""

from dataclasses import dataclass

from socgen.lib.project import address_allocator, interrupt_allocator
from socgen.lib.project.allocation_lock import reject_input
from socgen.lib.project.project_model import ProjectInputs


@dataclass(frozen=True)
class Allocations:
    addresses: dict
    interrupts: dict


def allocate_addresses(inputs: ProjectInputs, regions: list[dict]) -> dict:
    pools = inputs.project["address_pools"]
    if not pools:
        reject_input("project.address_pools must not be empty", code="SOCGEN-E423")
    requests = []
    for name, instance in inputs.enabled.items():
        address = inputs.entries[instance["type"]]["address"]
        island = instance.get("island")
        pool = inputs.project["islands"][island]["address_pool"] if island else address["pool"]
        primary = {
            "name": name,
            "type": instance["type"],
            "island": instance.get("island", ""),
            "pool": pool,
            "size": instance.get("size", address.get("default_size")),
            "min_size": address["alignment"],
            "alignment": address["alignment"],
            "address": instance["address"],
        }
        requests.append(primary)
        for alias in instance.get("aliases", []):
            requests.append(
                {
                    **primary,
                    "name": alias["name"],
                    "address": alias["address"],
                    "type": f"{instance['type']}_alias",
                }
            )
    reserved = [
        {
            "name": f"base:{region['name']}",
            "base": region["start"],
            "size": region["end"] - region["start"],
        }
        for region in regions
    ]
    for name, pool in sorted(pools.items()):
        for index, span in enumerate(pool.get("reserved", [])):
            reserved.append(
                {
                    "name": f"pool:{name}:reserved:{index}",
                    "base": span["start"],
                    "size": span["end"] - span["start"],
                }
            )
    return address_allocator.allocate(
        pools=pools,
        requests=requests,
        address_width=inputs.system["address_width"],
        previous_lock=inputs.previous["address"],
        reserved=reserved,
    )


def plic_source_limit(inputs: ProjectInputs) -> int:
    for name in sorted(inputs.enabled):
        instance = inputs.enabled[name]
        if "interrupt_controller" in inputs.entries[instance["type"]]["system_roles"]:
            return instance["parameters"].get("source_count", 511)
    return 511


def allocate_interrupts(inputs: ProjectInputs, interrupts: list[dict]) -> dict:
    requests = []
    for name, instance in inputs.enabled.items():
        contract = inputs.entries[instance["type"]]["interrupts"]
        if contract["role"] != "plic_source":
            continue
        irq = instance["irq"]
        if irq["mode"] == "none":
            reject_input(f"peripheral {name} requires an IRQ", code="SOCGEN-E421")
        for index in range(contract["count"]):
            requests.append(
                {
                    "name": name,
                    "type": instance["type"],
                    "irq_index": index,
                    "irq": irq if index == 0 else "auto",
                }
            )

    reserved = {}
    for interrupt in interrupts:
        key = f"base:{interrupt['name']}"
        reserved[key] = {
            "source": interrupt["source"],
            "name": key,
            "irq_index": 0,
            "type": "base",
            "mode": "locked_auto",
        }
    previous = inputs.previous["interrupt"]
    if reserved:
        saved = previous.get("interrupts", {})
        if not isinstance(saved, dict):
            reject_input("IRQ lock interrupts must be a map", code="SOCGEN-E421")
        previous = {**previous, "interrupts": {**reserved, **saved}}
    return interrupt_allocator.allocate(
        requests=requests, max_source=plic_source_limit(inputs), previous_lock=previous
    )


def stable_order(
    names: list[str], previous: dict | None, preferred: list[str] | None = None
) -> list[str]:
    """Compact surviving indices, then keep base order before sorting new names."""
    remaining = set(names)
    result = []
    if previous is None:
        previous = {}
    if not isinstance(previous, dict) or any(
        type(index) is not int or index < 0 for index in previous.values()
    ):
        reject_input("allocation lock indices must map names to non-negative integers")
    if len(set(previous.values())) != len(previous):
        reject_input("allocation lock indices must be unique")
    prior = sorted(previous, key=previous.__getitem__)
    for name in [*prior, *(preferred or [])]:
        if name in remaining:
            result.append(name)
            remaining.remove(name)
    return result + sorted(remaining)


def assign_indices(entries: dict[str, dict], previous: dict | None) -> dict[str, dict]:
    indexed = [name for name, entry in entries.items() if "index" in entry]
    indexed.sort(key=lambda name: entries[name]["index"])
    order = stable_order(list(entries), previous, indexed)
    return {name: {**entries[name], "index": index} for index, name in enumerate(order)}


def assign_array_indices(entries: list[dict], previous: dict | None) -> list[dict]:
    by_name = {entry["name"]: entry for entry in entries}
    if len(by_name) != len(entries):
        reject_input("duplicate fabric entry name while assigning indices", code="SOCGEN-E423")
    return list(assign_indices(by_name, previous).values())
