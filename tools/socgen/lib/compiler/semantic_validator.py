from socgen.lib.support import (
    difference,
    enumerate_values,
    has_value,
    items,
    lookup,
    parse_int,
    sliding_windows,
    stringify,
    unique,
)


class Error(Exception):
    pass


def validate(canonical):
    config = require_hash(canonical, "canonical configuration")
    masters = require_array(config.get("masters"), "masters")
    targets = require_hash(config.get("targets"), "targets")
    regions = require_array(config.get("regions"), "regions")
    paths = require_array(config.get("paths"), "paths")
    islands = require_array(config.get("islands"), "islands")
    peripherals = require_array(config.get("peripherals"), "peripherals")
    clocks = require_hash(config.get("clock_domains"), "clock_domains")
    master_names = unique_names(masters, "masters")
    target_names = list(targets.keys())
    if any(not stringify(name) for name in target_names):
        reject_input("target names must be non-empty")
    if len(unique(target_names)) != len(target_names):
        reject_input("target names must be unique")
    validate_indices(masters, "masters")
    validate_indices(list(targets.values()), "targets")
    unique_names(regions, "regions")
    island_names = unique_names(islands, "islands")
    peripheral_names = unique_names(peripherals, "peripherals")
    fabric_clock = stringify(require_hash(config.get("fabric"), "fabric").get("clock_domain"))
    if bool(fabric_clock) and fabric_clock not in clocks:
        reject_input(f"fabric references unknown clock domain {stringify(fabric_clock)}")
    for entry in masters:
        validate_endpoint_clock(entry, f"master {stringify(entry.get('name'))}", clocks)
    for name, entry in items(targets):
        validate_endpoint_clock(entry, f"target {name}", clocks)

    def parse_range(region):
        label = f"region {stringify(region.get('name'))}"
        target = stringify(region.get("target"))
        if target not in targets:
            reject_input(f"{label} references unknown target {stringify(target)}")
        access = require_array(region.get("access"), f"{label}.access")
        unknown = difference(access, master_names)
        if unknown:
            reject_input(
                f"{label} references unknown masters {stringify(','.join(map(stringify, unknown)))}"
            )
        if len(unique(access)) != len(access):
            reject_input(f"{label}.access has duplicates")
        start_address = integer(region.get("start"), f"{label}.start")
        end_address = integer(region.get("end"), f"{label}.end")
        if not (start_address >= 0 and start_address < end_address):
            reject_input(f"{label} has invalid range")
        validate_region_contract(region, label, difference(end_address, start_address))
        return [start_address, end_address, region.get("name")]

    ranges = sorted(
        [parse_range(region) for region in regions], key=lambda element: lookup(element, 0)
    )
    for left, right in sliding_windows(ranges, 2):
        if lookup(right, 0) < lookup(left, 1):
            reject_input(
                f"regions {stringify(lookup(left, 2))} and {stringify(lookup(right, 2))} overlap"
            )

    def parse_path_identity(path):
        master = stringify(path.get("master"))
        region_name = stringify(path.get("region"))
        target = stringify(path.get("target"))
        if master not in master_names:
            reject_input(
                f"path {stringify(master)}->{stringify(region_name)} references unknown master"
            )
        region = next((entry for entry in regions if entry.get("name") == region_name), None)
        if not has_value(region):
            reject_input(
                f"path {stringify(master)}->{stringify(region_name)} references unknown region"
            )
        if region.get("target") != target:
            reject_input(f"path {stringify(master)}->{stringify(region_name)} target mismatch")
        if master not in region.get("access"):
            reject_input(
                f"path {stringify(master)}->{stringify(region_name)} is not allowed by region ACL"
            )
        require_array(
            path.get("bridges"), f"path {stringify(master)}->{stringify(region_name)}.bridges"
        )
        return [master, region_name]

    path_identities = [parse_path_identity(path) for path in paths]
    if len(unique(path_identities)) != len(path_identities):
        reject_input("paths have duplicate master/region identities")
    for island in islands:
        label = f"island {stringify(island.get('name'))}"
        if island.get("target") not in target_names:
            reject_input(f"{label} references unknown target {stringify(island.get('target'))}")
        validate_endpoint_clock(island, label, clocks)
        members = require_array(island.get("peripherals"), f"{label}.peripherals")
        unknown = difference(members, peripheral_names)
        if unknown:
            reject_input(
                f"{label} references unknown peripherals {stringify(','.join(map(stringify, unknown)))}"
            )
    for peripheral in peripherals:
        if peripheral.get("island") not in island_names:
            reject_input(
                f"peripheral {stringify(peripheral.get('name'))} references unknown island {stringify(peripheral.get('island'))}"
            )
    validate_software(config.get("software"))
    return True


def validate_software(value):
    software = require_hash(value, "software")
    contract_fields = ["xlen", "march", "mabi", "code_model"]
    present = [field for field in contract_fields if field in software]
    if not present:
        return None
    missing = difference(contract_fields, present)
    if missing:
        reject_input(
            f"software architecture contract missing {stringify(','.join(map(stringify, missing)))}"
        )
    xlen = integer(software.get("xlen"), "software.xlen")
    if xlen not in [32, 64]:
        reject_input("software.xlen must be 32 or 64")
    march = stringify(software.get("march"))
    if not march.startswith(f"rv{stringify(xlen)}"):
        reject_input(f"software.march {stringify(march)} does not match xlen {stringify(xlen)}")
    if xlen == 32:
        valid_abis = ["ilp32", "ilp32f", "ilp32d"]
    else:
        valid_abis = ["lp64", "lp64f", "lp64d"]
    if stringify(software.get("mabi")) not in valid_abis:
        reject_input(
            f"software.mabi {stringify(software.get('mabi'))} is invalid for xlen {stringify(xlen)}"
        )
    if stringify(software.get("code_model")) not in ["medlow", "medany"]:
        return reject_input("software.code_model must be medlow or medany")


def validate_indices(entries, label):
    for entry, index in enumerate_values(entries):
        if "index" not in entry:
            continue
        if entry.get("index") != index:
            reject_input(f"{label}[{index}] index mismatch")
    return entries


def validate_endpoint_clock(entry, label, clocks):
    clock = stringify(entry.get("clock_domain"))
    if bool(clock) and clock not in clocks:
        return reject_input(f"{label} references unknown clock domain {clock}")


def validate_region_contract(region, label, window_size):
    if "attributes" in region:
        attributes = require_hash(region.get("attributes"), f"{label}.attributes")
        kind = stringify(attributes.get("kind"))
        if kind not in ["memory", "mmio"]:
            reject_input(f"{label}.attributes.kind is invalid")
        for field in ["cacheable", "executable", "idempotent"]:
            if not isinstance(lookup(attributes, field), bool):
                reject_input(f"{label}.attributes.{field} must be boolean")
        if kind == "mmio" and attributes.get("cacheable") is True:
            reject_input(f"{label} MMIO cannot be cacheable")
    if "implementation" not in region:
        return None
    implementation = require_hash(region.get("implementation"), f"{label}.implementation")
    implemented_size = integer(
        implementation.get("implemented_size"), f"{label}.implementation.implemented_size"
    )
    if not implemented_size > 0:
        reject_input(f"{label}.implementation.implemented_size must be positive")
    if implemented_size > window_size:
        reject_input(f"{label}.implementation.implemented_size exceeds window")
    policy = stringify(implementation.get("out_of_capacity", ""))
    if implemented_size < window_size:
        if policy not in ["alias", "decerr"]:
            return reject_input(f"{label}.implementation.out_of_capacity must be alias or decerr")
    elif bool(policy) and policy not in ["none", "alias", "decerr"]:
        return reject_input(f"{label}.implementation.out_of_capacity is invalid")


def unique_names(entries, label):
    names = [stringify(require_hash(entry, f"{label} entry").get("name")) for entry in entries]
    if any(not element for element in names):
        reject_input(f"{label} names must be non-empty")
    if len(unique(names)) != len(names):
        reject_input(f"{label} names must be unique")
    return names


def require_hash(value, label):
    if not isinstance(value, dict):
        reject_input(f"{label} must be a map")
    return value


def require_array(value, label):
    if not isinstance(value, list):
        reject_input(f"{label} must be an array")
    return value


def integer(value, label):
    try:
        if type(value) is int:
            return value
        return parse_int(stringify(value), 0)
    except (ValueError, TypeError):
        return reject_input(f"{label} must be an integer")


def reject_input(message):
    raise Error(message)
