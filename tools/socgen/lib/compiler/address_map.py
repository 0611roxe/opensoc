"""Validate region ranges, APB islands, peripheral windows and interrupt bindings."""

import os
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
from socgen.lib.support import (
    enumerate_values,
    has_value,
    items,
    lookup,
    read_yaml_text,
    sliding_windows,
    sorted_entries,
    stringify,
    unique,
)


def resolve_regions(address_width, config, master_names, target_names, *, root):
    regions = resource_allocator.array(
        array_value(config.get("regions"), "regions"), label="regions"
    )
    if not regions:
        fail_config("at least one region is required")
    region_names = [name_value(entry.get("name"), "region.name") for entry in regions]
    if len(unique(region_names)) != len(region_names):
        fail_config("region names must be unique")
    master_set = set(master_names)

    def build_region_data(region, index):
        map_value(region, f"region[{index}]")
        name = lookup(region_names, index)
        target = name_value(region.get("target"), f"region {name}.target")
        if target not in target_names:
            fail_config(f"region {name} target {stringify(target)} is undefined")
        start_addr = integer(region.get("start"), f"region {name}.start")
        end_addr = integer(region.get("end"), f"region {name}.end")
        if not (start_addr >= 0 and start_addr < end_addr and (end_addr <= 1 << address_width)):
            fail_config(f"region {name} has invalid range")
        access = [
            stringify(element)
            for element in array_value(region.get("access"), f"region {name}.access")
        ]
        if not access:
            fail_config(f"region {name}.access is empty")
        for master in access:
            if master not in master_set:
                fail_config(f"region {name} refers to unknown master {stringify(master)}")
        entry = {
            "name": name,
            "target": target,
            "start": start_addr,
            "end": end_addr,
            "access": access,
        }
        if "attributes" in region:
            entry["attributes"] = map_value(region.get("attributes"), f"region {name}.attributes")
        if "implementation" in region:
            implementation = map_value(
                region.get("implementation"), f"region {name}.implementation"
            )
            entry["implementation"] = {
                "implemented_size": integer(
                    implementation.get("implemented_size"), f"region {name}.implemented_size"
                ),
                "out_of_capacity": stringify(implementation.get("out_of_capacity", "")),
            }
        return entry

    region_data = [
        build_region_data(region, index) for (region, index) in enumerate_values(regions)
    ]
    for left, right in sliding_windows(
        sorted_entries(region_data, key=lambda entry: entry.get("start")), 2
    ):
        if left.get("end") > right.get("start"):
            fail_config(
                f"regions {stringify(left.get('name'))} and {stringify(right.get('name'))} overlap"
            )
    reference_map_path = None
    if "reference_map" in config:
        reference_map_path = relative_path(config.get("reference_map"))
        reference_map_file = os.path.join(root, reference_map_path)
        if not os.path.isfile(reference_map_file):
            fail_config(f"reference map does not exist: {stringify(reference_map_path)}")
        reference_map = read_yaml_text(Path(reference_map_file).read_text())
        map_value(reference_map, "reference_map")
        if integer(reference_map.get("version"), "reference_map.version") != 1:
            fail_config("reference_map has unsupported version")
        reference_windows = array_value(reference_map.get("windows"), "reference_map.windows")

        def build_reference_by_name(window):
            map_value(window, "reference_map.window")
            name = name_value(window.get("name"), "reference_map.window.name")
            return [name, window]

        reference_by_name = dict(build_reference_by_name(window) for window in reference_windows)
        if len(reference_by_name) != len(reference_windows):
            fail_config("reference_map has duplicate window names")
        if sorted(reference_by_name) != sorted_entries(region_names):
            fail_config("reference_map region set does not match configuration")
        for region in region_data:
            window = reference_by_name[region.get("name")]
            if stringify(window.get("target")) != region.get("target"):
                fail_config(f"reference_map target mismatch for {stringify(region.get('name'))}")
            if not (
                integer(window.get("start"), f"reference_map {stringify(region.get('name'))}.start")
                == region.get("start")
                and integer(window.get("end"), f"reference_map {stringify(region.get('name'))}.end")
                == region.get("end")
            ):
                fail_config(f"reference_map range mismatch for {stringify(region.get('name'))}")
            map_access = sorted(
                [
                    stringify(element)
                    for element in array_value(
                        window.get("access"),
                        f"reference_map {stringify(region.get('name'))}.access",
                    )
                ]
            )
            if map_access != sorted_entries(region.get("access")):
                fail_config(f"reference_map access mismatch for {stringify(region.get('name'))}")
    return region_names, region_data, reference_map_path


def resolve_islands_and_interrupts(
    address_width, config, known_domains, region_data, region_names, targets
):
    islands = map_value(config.get("islands", {}), "islands")

    def build_island_data(name, island):
        map_value(island, f"island {name}")
        protocol = stringify(island.get("protocol"))
        target = name_value(island.get("target"), f"island {name}.target")
        if protocol not in ["apb3", "apb4"]:
            fail_config(f"island {name} has unsupported protocol {protocol}")
        if target not in targets:
            fail_config(f"island {name} target {stringify(target)} is undefined")
        if stringify(lookup(targets, target).get("protocol")) != protocol:
            fail_config(f"island {name} protocol mismatch")
        domain = stringify(island.get("clock_domain"))
        if domain not in known_domains:
            fail_config(f"island {name} refers to unknown clock_domain {domain}")
        peripherals = array_value(island.get("peripherals", []), f"island {name}.peripherals")

        def build_window(window, window_index):
            map_value(window, f"island {name}.windows[{stringify(window_index)}]")
            start_addr = integer(
                window.get("start"), f"island {name}.windows[{stringify(window_index)}].start"
            )
            end_addr = integer(
                window.get("end"), f"island {name}.windows[{stringify(window_index)}].end"
            )
            if not (start_addr >= 0 and start_addr < end_addr and (end_addr <= 1 << address_width)):
                fail_config(f"island {name}.windows[{stringify(window_index)}] has invalid range")
            return {"start": start_addr, "end": end_addr}

        windows = [
            build_window(window, window_index)
            for (window, window_index) in enumerate_values(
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

    def build_peripheral_data(peripheral, index):
        map_value(peripheral, f"peripheral[{index}]")
        name = name_value(peripheral.get("name"), "peripheral.name")
        island = name_value(peripheral.get("island"), f"peripheral {name}.island")
        island_entry = next((entry for entry in island_data if entry.get("name") == island), None)
        if not has_value(island_entry):
            fail_config(f"peripheral {name} refers to unknown island {stringify(island)}")
        region = next((entry for entry in region_data if entry.get("name") == name), None)
        if not has_value(region):
            fail_config(f"peripheral {name} must have a matching region")
        if region.get("target") != island_entry.get("target"):
            fail_config(
                f"peripheral {name} region target does not match island {stringify(island)}"
            )
        start_addr = integer(peripheral.get("start"), f"peripheral {name}.start")
        end_addr = integer(peripheral.get("end"), f"peripheral {name}.end")
        if not (start_addr == region.get("start") and end_addr == region.get("end")):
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
            alias_region = next(
                (entry for entry in region_data if entry.get("name") == alias_name), None
            )
            if not has_value(alias_region):
                fail_config(
                    f"peripheral {name} alias {stringify(alias_name)} must have a matching region"
                )
            if alias_region.get("target") != island_entry.get("target"):
                fail_config(
                    f"peripheral {name} alias {stringify(alias_name)} region target does not match island {stringify(island)}"
                )
            alias_start = integer(
                alias_entry.get("start"), f"peripheral {name} alias {stringify(alias_name)}.start"
            )
            alias_end = integer(
                alias_entry.get("end"), f"peripheral {name} alias {stringify(alias_name)}.end"
            )
            if not (
                alias_start == alias_region.get("start") and alias_end == alias_region.get("end")
            ):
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
            for (alias_entry, alias_index) in enumerate_values(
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
        for (peripheral, index) in enumerate_values(
            array_value(config.get("peripherals", []), "peripherals")
        )
    ]
    irq_values = [
        element for element in [entry.get("irq") for entry in peripheral_data] if element != 0
    ]
    if len(unique(irq_values)) != len(irq_values):
        fail_config("peripheral IRQ numbers must be unique")
    peripheral_names = [entry.get("name") for entry in peripheral_data]

    def build_interrupt_data(entry):
        if entry.get("irq") == 0:
            return None
        return {
            "name": entry.get("name"),
            "source": entry.get("irq"),
            "owner": entry.get("name"),
            "clock_domain": None,
            "plic_target": "machine_external",
        }

    interrupt_data = [
        entry
        for entry in (build_interrupt_data(entry) for entry in peripheral_data)
        if entry is not None and entry is not False
    ]
    explicit_interrupts = array_value(config.get("interrupts", []), "interrupts")
    for interrupt, index in enumerate_values(explicit_interrupts):
        map_value(interrupt, f"interrupt[{index}]")
        name = name_value(interrupt.get("name"), f"interrupt[{index}].name")
        source = integer(interrupt.get("source"), f"interrupt {name}.source")
        if not source > 0:
            fail_config(f"interrupt {name}.source must be positive")
        owner = name_value(interrupt.get("owner"), f"interrupt {name}.owner")
        if not (owner in region_names or owner in peripheral_names):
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
    return island_data, peripheral_data, interrupt_data
