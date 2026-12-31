import functools

from socgen.lib.support import (
    enumerate_values,
    has_value,
    index_of,
    lookup,
    parse_int,
    stringify,
    union,
    unique,
)


class Error(Exception):
    pass


def plan(canonical):
    try:
        features = mapping(canonical.get("features", {}), "features")
        cfg = mapping(features.get("runtime_config", {}), "features.runtime_config")
        enabled = boolean(cfg.get("enabled", False), "features.runtime_config.enabled")
        if not has_value(enabled):
            return disabled_contract()
        masters = canonical["masters"]
        regions = canonical["regions"]
        abi = canonical["configuration_abi"]
        size = 1 << integer(abi["address_width"], "configuration_abi.address_width")
        base = integer(cfg["base_address"], "features.runtime_config.base_address")
        if base % size != 0:
            reject_input("features.runtime_config.base_address must align to the ABI window")
        if not (base >= 0 and base + size <= 1 << 32):
            reject_input("features.runtime_config window exceeds 32-bit address space")
        requested = cfg.get(
            "authorized_masters", [cfg.get("management_master", lookup(masters, 0)["name"])]
        )
        if not (isinstance(requested, list) and bool(requested)):
            reject_input("features.runtime_config.authorized_masters must be a non-empty array")
        names = [stringify(element) for element in requested]
        if unique(names) != names:
            reject_input("features.runtime_config.authorized_masters contains duplicates")
        if len(names) != 1:
            reject_input("first management implementation supports exactly one authorized master")
        master_by_name = {stringify(master["name"]): master for master in masters}
        for name in names:
            master = lookup(master_by_name, name)
            if not has_value(master):
                reject_input(f"features.runtime_config references unknown master {name}")
            if stringify(master["protocol"]) != "axi4":
                reject_input(f"management master {name} must use AXI4")

        def build_overlap(region):
            start_address = integer(region["start"], f"region {region['name']}.start")
            end_address = integer(region["end"], f"region {region['name']}.end")
            return base < end_address and base + size > start_address

        overlap = next((region for region in regions if build_overlap(region)), None)
        if has_value(overlap):
            reject_input(f"management window overlaps region {overlap['name']}")

        def build_mask(value, name):
            return union(value, 1 << index_of(masters, master_by_name[name]))

        mask = functools.reduce(build_mask, names, 0)
        boot_regions = cfg.get("boot_regions", [])
        if not isinstance(boot_regions, list):
            reject_input("features.runtime_config.boot_regions must be an array")
        boot_names = [stringify(element) for element in boot_regions]
        if unique(boot_names) != boot_names:
            reject_input("features.runtime_config.boot_regions contains duplicates")
        region_by_name = {
            stringify(region["name"]): [region, index]
            for (region, index) in enumerate_values(regions)
        }

        def build_boot_region_mask(value, region_name):
            entry = lookup(region_by_name, region_name)
            if not has_value(entry):
                reject_input(
                    f"features.runtime_config references unknown boot region {stringify(region_name)}"
                )
            (region, index) = entry
            access = region.get("access", [])
            if lookup(names, 0) not in access:
                reject_input(
                    f"management master {stringify(lookup(names, 0))} cannot access boot region {stringify(region_name)}"
                )
            return union(value, 1 << index)

        boot_region_mask = functools.reduce(build_boot_region_mask, boot_names, 0)
        return {
            "enabled": True,
            "base_address": base,
            "size_bytes": size,
            "authorized_masters": names,
            "authorized_master_mask": mask,
            "boot_regions": boot_names,
            "boot_region_mask": boot_region_mask,
            "reset_fabric_enable": bool(boot_names),
            "routing": "ingress_pre_fabric",
            "clock_domain": canonical["fabric"].get("clock_domain", "fabric"),
            "timeout_cycles": bounded(
                cfg.get("timeout_cycles", 100000),
                1,
                10000000,
                "features.runtime_config.timeout_cycles",
            ),
        }
    except KeyError as error:
        raise Error(f"management planning missing {stringify(error.args[0])}")


def disabled_contract():
    return {
        "enabled": False,
        "base_address": 0,
        "size_bytes": 0,
        "authorized_masters": [],
        "authorized_master_mask": 0,
        "boot_regions": [],
        "boot_region_mask": 0,
        "reset_fabric_enable": False,
        "routing": "disabled",
        "clock_domain": "",
        "timeout_cycles": 0,
    }


def mapping(value, label):
    if not isinstance(value, dict):
        reject_input(f"{label} must be a map")
    return value


def boolean(value, label):
    if not isinstance(value, bool):
        reject_input(f"{label} must be boolean")
    return value


def bounded(value, minimum, maximum, label):
    number = integer(value, label)
    if not minimum <= number <= maximum:
        reject_input(f"{label} must be in {stringify(minimum)}..{stringify(maximum)}")
    return number


def integer(value, label):
    try:
        if type(value) is int:
            return value
        return parse_int(stringify(value), 0)
    except (ValueError, TypeError):
        return reject_input(f"{label} must be an integer")


def reject_input(message):
    raise Error(message)
