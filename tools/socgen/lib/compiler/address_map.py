"""Validate region ranges, APB islands, peripheral windows and interrupt bindings."""

from dataclasses import dataclass
from itertools import pairwise
from pathlib import Path

import socgen.lib.project.resource_allocator as resource_allocator
from socgen.lib.compiler.config_values import (
    array_value,
    fail_config,
    integer,
    map_value,
    name_value,
    relative_path,
)
from socgen.lib.compiler.endpoint_resolution import Endpoints
from socgen.lib.support import (
    freeze,
    has_value,
    items,
    read_yaml_file,
    stringify,
    unique,
)


@dataclass(frozen=True, kw_only=True)
class Region:
    name: str
    target: str
    start: int
    end: int
    access: tuple[str, ...]
    attributes: dict | None = None
    implementation: dict | None = None

    @classmethod
    def parse(cls, entry: dict, endpoints: Endpoints, address_width: int) -> "Region":
        name = name_value(entry["name"], "region.name")
        label = f"region {name}"
        target = name_value(entry.get("target"), f"{label}.target")
        if target not in endpoints.targets:
            fail_config(f"{label} target {target} is undefined")
        start, end = _window(entry, label, address_width)
        access = tuple(map(stringify, array_value(entry.get("access"), f"{label}.access")))
        if not access:
            fail_config(f"{label}.access is empty")
        for master in access:
            if master not in endpoints.masters:
                fail_config(f"{label} refers to unknown master {master}")
        attributes = implementation = None
        if "attributes" in entry:
            attributes = freeze(map_value(entry["attributes"], f"{label}.attributes"))
        if "implementation" in entry:
            value = map_value(entry["implementation"], f"{label}.implementation")
            implementation = freeze(
                {
                    "implemented_size": integer(
                        value.get("implemented_size"), f"{label}.implemented_size"
                    ),
                    "out_of_capacity": stringify(value.get("out_of_capacity", "")),
                }
            )
        return cls(
            name=name,
            target=target,
            start=start,
            end=end,
            access=access,
            attributes=attributes,
            implementation=implementation,
        )

    def as_record(self) -> dict:
        record = {
            "name": self.name,
            "target": self.target,
            "start": self.start,
            "end": self.end,
            "access": list(self.access),
        }
        if self.attributes is not None:
            record["attributes"] = self.attributes
        if self.implementation is not None:
            record["implementation"] = self.implementation
        return record


def _window(value: dict, label: str, address_width: int) -> tuple[int, int]:
    start = integer(value.get("start"), f"{label}.start")
    end = integer(value.get("end"), f"{label}.end")
    if not 0 <= start < end <= 1 << address_width:
        fail_config(f"{label} has invalid range")
    return start, end


@dataclass(frozen=True, kw_only=True)
class AddressMap:
    regions: dict[str, Region]
    reference_map: str | None

    def contains(self, address: int) -> bool:
        return any(r.start <= address < r.end for r in self.regions.values())


def resolve_regions(
    address_width: int, config: dict, endpoints: Endpoints, *, root: str
) -> AddressMap:
    entries = resource_allocator.array(config.get("regions"), label="regions")
    if not entries:
        fail_config("at least one region is required")
    regions = {}
    for entry in entries:
        region = Region.parse(entry, endpoints, address_width)
        regions[region.name] = region
    # Address ordering is only for overlap checks. Keep the allocated ABI order.
    for left, right in pairwise(sorted(regions.values(), key=lambda region: region.start)):
        if left.end > right.start:
            fail_config(f"regions {left.name} and {right.name} overlap")
    reference = None
    if "reference_map" in config:
        reference = relative_path(config["reference_map"])
        _check_reference(root, reference, regions)
    return AddressMap(regions=freeze(regions), reference_map=reference)


def _check_reference(root: str, path: str, regions: dict[str, Region]) -> None:
    source = Path(root) / path
    if not source.is_file():
        fail_config(f"reference map does not exist: {path}")
    reference = map_value(read_yaml_file(source), "reference_map")
    if integer(reference.get("version"), "reference_map.version") != 1:
        fail_config("reference_map has unsupported version")
    windows = {}
    for item in array_value(reference.get("windows"), "reference_map.windows"):
        window = map_value(item, "reference_map.window")
        name = name_value(window.get("name"), "reference_map.window.name")
        if name in windows:
            fail_config("reference_map has duplicate window names")
        windows[name] = window
    if windows.keys() != regions.keys():
        fail_config("reference_map region set does not match configuration")
    for name, region in regions.items():
        window = windows[name]
        if stringify(window.get("target")) != region.target:
            fail_config(f"reference_map target mismatch for {name}")
        if (
            integer(window.get("start"), f"reference_map {name}.start") != region.start
            or integer(window.get("end"), f"reference_map {name}.end") != region.end
        ):
            fail_config(f"reference_map range mismatch for {name}")
        access = array_value(window.get("access"), f"reference_map {name}.access")
        if sorted(map(stringify, access)) != sorted(region.access):
            fail_config(f"reference_map access mismatch for {name}")


@dataclass(frozen=True, kw_only=True)
class PeripheralMap:
    islands: list[dict]
    peripherals: list[dict]
    interrupts: list[dict]


def resolve_islands_and_interrupts(
    address_width: int, config: dict, endpoints: Endpoints, addresses: AddressMap
) -> PeripheralMap:
    targets = endpoints.targets
    known_domains = endpoints.clock_domains
    regions = addresses.regions
    islands = map_value(config.get("islands", {}), "islands")

    def build_island_data(name, island):
        map_value(island, f"island {name}")
        protocol = stringify(island.get("protocol"))
        target = name_value(island.get("target"), f"island {name}.target")
        if protocol not in ["apb3", "apb4"]:
            fail_config(f"island {name} has unsupported protocol {protocol}")
        if target not in targets:
            fail_config(f"island {name} target {stringify(target)} is undefined")
        if targets[target].protocol != protocol:
            fail_config(f"island {name} protocol mismatch")
        domain = stringify(island.get("clock_domain"))
        if domain not in known_domains:
            fail_config(f"island {name} refers to unknown clock_domain {domain}")
        peripherals = array_value(island.get("peripherals", []), f"island {name}.peripherals")

        def build_window(window, window_index):
            label = f"island {name}.windows[{window_index}]"
            start_addr, end_addr = _window(map_value(window, label), label, address_width)
            return {"start": start_addr, "end": end_addr}

        windows = [
            build_window(window, window_index)
            for window_index, window in enumerate(
                array_value(island.get("windows", []), f"island {name}.windows")
            )
        ]
        return {
            "name": stringify(name),
            "protocol": protocol,
            "target": target,
            "clock_domain": domain,
            "peripherals": [stringify(element) for element in peripherals],
            "windows": windows,
        }

    island_data = [build_island_data(name, island) for (name, island) in items(islands)]

    by_island = {entry["name"]: entry for entry in island_data}

    def build_peripheral_data(peripheral, index):
        map_value(peripheral, f"peripheral[{index}]")
        name = name_value(peripheral.get("name"), "peripheral.name")
        island = name_value(peripheral.get("island"), f"peripheral {name}.island")
        island_entry = by_island.get(island)
        if not has_value(island_entry):
            fail_config(f"peripheral {name} refers to unknown island {stringify(island)}")
        region = regions.get(name)
        if not has_value(region):
            fail_config(f"peripheral {name} must have a matching region")
        if region.target != island_entry.get("target"):
            fail_config(
                f"peripheral {name} region target does not match island {stringify(island)}"
            )
        start_addr = integer(peripheral.get("start"), f"peripheral {name}.start")
        end_addr = integer(peripheral.get("end"), f"peripheral {name}.end")
        if not (start_addr == region.start and end_addr == region.end):
            fail_config(f"peripheral {name} range does not match region")
        irq = integer(peripheral.get("irq", 0), f"peripheral {name}.irq")
        if irq < 0:
            fail_config(f"peripheral {name} irq must be non-negative")
        if name not in island_entry.get("peripherals"):
            fail_config(f"peripheral {name} is not listed by island {stringify(island)}")
        if island_entry.get("windows"):
            covered = any(
                start_addr >= window.get("start") and end_addr <= window.get("end")
                for window in island_entry.get("windows")
            )
            if not has_value(covered):
                fail_config(f"peripheral {name} is outside island {stringify(island)} windows")

        def build_alias(alias_entry, alias_index):
            map_value(alias_entry, f"peripheral {name}.aliases[{stringify(alias_index)}]")
            alias_name = name_value(
                alias_entry.get("name"), f"peripheral {name}.aliases[{stringify(alias_index)}].name"
            )
            if alias_name == name:
                fail_config(f"peripheral {name} alias must have a distinct name")
            alias_region = regions.get(alias_name)
            if not has_value(alias_region):
                fail_config(
                    f"peripheral {name} alias {stringify(alias_name)} must have a matching region"
                )
            if alias_region.target != island_entry.get("target"):
                fail_config(
                    f"peripheral {name} alias {stringify(alias_name)} region target does not match island {stringify(island)}"
                )
            alias_start = integer(
                alias_entry.get("start"), f"peripheral {name} alias {stringify(alias_name)}.start"
            )
            alias_end = integer(
                alias_entry.get("end"), f"peripheral {name} alias {stringify(alias_name)}.end"
            )
            if not (alias_start == alias_region.start and alias_end == alias_region.end):
                fail_config(
                    f"peripheral {name} alias {stringify(alias_name)} range does not match region"
                )
            if island_entry.get("windows"):
                alias_covered = any(
                    alias_start >= window.get("start") and alias_end <= window.get("end")
                    for window in island_entry.get("windows")
                )
                if not has_value(alias_covered):
                    fail_config(
                        f"peripheral {name} alias {stringify(alias_name)} is outside island {stringify(island)} windows"
                    )
            return {"name": alias_name, "start": alias_start, "end": alias_end}

        aliases = [
            build_alias(alias_entry, alias_index)
            for alias_index, alias_entry in enumerate(
                array_value(peripheral.get("aliases", []), f"peripheral {name}.aliases")
            )
        ]
        return {
            "name": name,
            "island": island,
            "start": start_addr,
            "end": end_addr,
            "aliases": aliases,
            "irq": irq,
        }

    peripheral_data = [
        build_peripheral_data(peripheral, index)
        for index, peripheral in enumerate(
            array_value(config.get("peripherals", []), "peripherals")
        )
    ]
    irq_values = [entry["irq"] for entry in peripheral_data if entry["irq"]]
    if len(set(irq_values)) != len(irq_values):
        fail_config("peripheral IRQ numbers must be unique")
    peripheral_names = {entry["name"] for entry in peripheral_data}
    interrupt_data = [
        {
            "name": entry["name"],
            "source": entry["irq"],
            "owner": entry["name"],
            "clock_domain": None,
            "plic_target": "machine_external",
        }
        for entry in peripheral_data
        if entry["irq"]
    ]
    explicit_interrupts = array_value(config.get("interrupts", []), "interrupts")
    for index, interrupt in enumerate(explicit_interrupts):
        map_value(interrupt, f"interrupt[{index}]")
        name = name_value(interrupt.get("name"), f"interrupt[{index}].name")
        source = integer(interrupt.get("source"), f"interrupt {name}.source")
        if not source > 0:
            fail_config(f"interrupt {name}.source must be positive")
        owner = name_value(interrupt.get("owner"), f"interrupt {name}.owner")
        if not (owner in regions or owner in peripheral_names):
            fail_config(f"interrupt {name} owner {stringify(owner)} is undefined")
        domain = stringify(interrupt.get("clock_domain"))
        if domain not in known_domains:
            fail_config(f"interrupt {name} refers to unknown clock_domain {domain}")
        plic_target = stringify(interrupt.get("plic_target", "machine_external"))
        if plic_target not in ["machine_external", "supervisor_external"]:
            fail_config(f"interrupt {name} has unsupported plic_target {stringify(plic_target)}")
        sync_chain = [
            name_value(stage, f"interrupt {name}.sync_chain stage")
            for stage in array_value(
                interrupt.get("sync_chain", []), f"interrupt {name}.sync_chain"
            )
        ]
        interrupt_data.append(
            {
                "name": name,
                "source": source,
                "owner": owner,
                "clock_domain": domain,
                "plic_target": plic_target,
                "sync_chain": sync_chain,
            }
        )
    interrupt_names = [entry.get("name") for entry in interrupt_data]
    interrupt_sources = [entry.get("source") for entry in interrupt_data]
    if len(unique(interrupt_names)) != len(interrupt_names):
        fail_config("interrupt names must be unique")
    if len(unique(interrupt_sources)) != len(interrupt_sources):
        fail_config("PLIC interrupt source numbers must be unique")
    return PeripheralMap(
        islands=freeze(island_data),
        peripherals=freeze(peripheral_data),
        interrupts=freeze(interrupt_data),
    )
