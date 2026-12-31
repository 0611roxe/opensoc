import copy
import re
from pathlib import Path

from socgen.lib.support import (
    difference,
    dig,
    enumerate_values,
    freeze,
    has_value,
    items,
    lookup,
    match_pattern,
    parse_int,
    read_yaml_text,
    replace_text,
    sorted_entries,
    stringify,
    unique,
    yaml_text,
)


class Error(Exception):
    pass


SCHEMA = 2
MINOR = 0
REQUIRED_TOP_LEVEL = [
    "schema",
    "ir_schema",
    "project_schema",
    "allocation_schema",
    "catalog_schema",
    "fragment_abi",
    "config",
    "config_schema",
    "backend",
    "pipeline",
    "fabric",
    "performance",
    "masters",
    "targets",
    "regions",
    "paths",
    "islands",
    "peripherals",
    "interrupts",
    "clock_domains",
    "providers",
    "software",
    "configuration_abi",
    "filelists",
    "features",
    "platform",
    "verification",
    "source_contract",
]


def build(value):
    document = string_key_copy(value)
    validate(document)
    return freeze(document)


def load(path):
    try:
        return build(read_yaml_text(Path(path).read_text()))
    except OSError:
        raise Error(f"resolved IR does not exist: {path}")
    except ValueError as error:
        raise Error(
            f"resolved IR YAML is invalid: {stringify(lookup(stringify(error).splitlines(True), 0).strip())}"
        )


def dump(value):
    return replace_text(yaml_text(build(value)), re.compile("\\A---\\s*\\n"), "", 1)


def validate(document):
    require_hash(document, "resolved IR")
    missing = [field for field in REQUIRED_TOP_LEVEL if field not in document]
    if missing:
        reject_input(f"missing top-level fields: {stringify(', '.join(map(stringify, missing)))}")
    validate_versions(document)
    if not match_pattern(
        stringify(document.get("config")), re.compile("\\A[a-zA-Z][a-zA-Z0-9_]*\\Z")
    ):
        reject_input("config must be a non-empty identifier")
    if not stringify(document.get("backend")):
        reject_input("backend must be non-empty")
    if not (type(document.get("config_schema")) is int and document.get("config_schema") > 0):
        reject_input("config_schema must be a positive integer")
    require_hash(document.get("pipeline"), "pipeline")
    for field in ["mode", "allocation_policy", "emitter_input"]:
        if not stringify(dig(document, "pipeline", field)):
            reject_input(f"pipeline.{field} must be non-empty")
    if dig(document, "pipeline", "mode") != "resolved_ir_only":
        reject_input("pipeline.mode must be resolved_ir_only")
    if dig(document, "pipeline", "emitter_input") != "resolved_ir":
        reject_input("pipeline.emitter_input must be resolved_ir")
    require_hash(document.get("fabric"), "fabric")
    require_hash(document.get("performance"), "performance")
    for field in ["islands", "peripherals", "interrupts"]:
        require_array(lookup(document, field), field)
    for field in [
        "clock_domains",
        "software",
        "configuration_abi",
        "features",
        "platform",
        "source_contract",
    ]:
        require_hash(lookup(document, field), field)
    require_array(
        dig(document, "source_contract", "integration_profile_resolution"),
        "source_contract.integration_profile_resolution",
    )
    if "master_implementations" in document["source_contract"]:
        require_array(
            dig(document, "source_contract", "master_implementations"),
            "source_contract.master_implementations",
        )
    require_array(document.get("providers"), "providers")
    require_hash(document.get("verification"), "verification")
    require_hash(document.get("filelists"), "filelists")
    if not (
        document.get("backend") == "topology_only"
        and (not document.get("configuration_abi"))
        and (not has_value(dig(document, "features", "runtime_config", "enabled")))
    ):
        validate_configuration_abi(document.get("configuration_abi"))
    masters = validate_indexed(document.get("masters"), "masters")
    targets = validate_indexed(document.get("targets"), "targets")
    regions = validate_indexed(document.get("regions"), "regions")
    paths = validate_indexed(document.get("paths"), "paths", named=False)
    validate_endpoints(masters, "master")
    validate_endpoints(targets, "target")
    validate_regions(regions, targets)
    validate_paths(paths, masters, regions, targets)
    validate_master_access(masters, len(regions))
    validate_software(document.get("software"))
    return True


def validate_versions(document):
    version = require_hash(document.get("ir_schema"), "ir_schema")
    if sorted(version) != ["major", "minor"]:
        reject_input("ir_schema must contain exactly major and minor")
    major = integer(version.get("major"), "ir_schema.major")
    minor = integer(version.get("minor"), "ir_schema.minor")
    if major != SCHEMA:
        reject_input(f"unsupported IR major {stringify(major)}")
    if not 0 <= minor <= MINOR:
        reject_input(f"unsupported IR minor {stringify(minor)}")
    if document.get("schema") != major:
        reject_input("schema and ir_schema.major differ")
    for field in ["project_schema", "allocation_schema", "catalog_schema", "fragment_abi"]:
        value = lookup(document, field)
        if not (type(value) is int and value >= 0):
            reject_input(f"{field} must be a non-negative integer")
    if document.get("project_schema") not in [1, 2]:
        reject_input("project_schema must be 1 or 2")
    if document.get("allocation_schema") not in [0, 1]:
        reject_input("allocation_schema must be 0 or 1")
    if document.get("catalog_schema") not in [0, 1, 2]:
        reject_input("catalog_schema must be 0, 1 or 2")
    if document.get("project_schema") == 2 and document.get("allocation_schema") != 1:
        reject_input("schema-2 project requires allocation_schema 1")
    if document.get("project_schema") == 2 and document.get("catalog_schema") == 0:
        reject_input("schema-2 project requires a versioned Catalog schema")
    if document.get("fragment_abi") != 2:
        return reject_input("fragment_abi must be 2")


def validate_indexed(value, label, *, named=True):
    entries = require_array(value, label)

    def parse_identity(entry, index):
        require_hash(entry, f"{label}[{index}]")
        if entry.get("index") != index:
            reject_input(f"{label}[{index}] index mismatch")
        if has_value(named):
            return stringify(entry.get("name"))
        return [stringify(entry.get("master")), stringify(entry.get("region"))]

    identities = [parse_identity(entry, index) for (entry, index) in enumerate_values(entries)]
    empty_identity = any(
        any(not element for element in identity) if isinstance(identity, list) else not identity
        for identity in identities
    )
    if has_value(empty_identity):
        reject_input(f"{label} identities must be non-empty")
    if len(unique(identities)) != len(identities):
        reject_input(f"{label} identities must be unique")
    return entries


def validate_endpoints(entries, kind):
    for entry, index in enumerate_values(entries):
        endpoint = require_hash(
            entry.get("endpoint"), f"{stringify(kind)} {stringify(entry.get('name'))} endpoint"
        )
        endpoint_name = stringify(endpoint.get("name", entry.get("name")))
        if endpoint_name != entry.get("name"):
            reject_input(f"{stringify(kind)} {stringify(entry.get('name'))} endpoint name mismatch")
        if "index" in endpoint:
            if endpoint.get("index") != index:
                reject_input(
                    f"{stringify(kind)} {stringify(entry.get('name'))} endpoint index mismatch"
                )
        require_array(
            entry.get("adapter_chain"),
            f"{stringify(kind)} {stringify(entry.get('name'))} adapter_chain",
        )
        require_hash(
            entry.get("performance"),
            f"{stringify(kind)} {stringify(entry.get('name'))} performance",
        )
        if entry.get("plan") is None:
            continue
        plan = require_hash(
            entry.get("plan"), f"{stringify(kind)} {stringify(entry.get('name'))} plan"
        )
        if plan.get("id") != entry.get("name"):
            reject_input(f"{stringify(kind)} {stringify(entry.get('name'))} plan id mismatch")
        if plan.get("index") != index:
            reject_input(f"{stringify(kind)} {stringify(entry.get('name'))} plan index mismatch")
        require_hash(
            entry.get("normalized_endpoint"),
            f"{stringify(kind)} {stringify(entry.get('name'))} normalized_endpoint",
        )
    return entries


def validate_regions(regions, targets):
    target_by_name = {target.get("name"): target for target in targets}
    for region in regions:
        target = lookup(target_by_name, region.get("target"))
        if not has_value(target):
            reject_input(
                f"region {stringify(region.get('name'))} references unknown target {stringify(region.get('target'))}"
            )
        if region.get("target_index") != target.get("index"):
            reject_input(f"region {stringify(region.get('name'))} target index mismatch")
        start_address = integer(
            region.get("start"), f"region {stringify(region.get('name'))} start"
        )
        end_address = integer(region.get("end"), f"region {stringify(region.get('name'))} end")
        if not (start_address >= 0 and start_address < end_address):
            reject_input(f"region {stringify(region.get('name'))} has invalid range")
        require_array(region.get("access"), f"region {stringify(region.get('name'))} access")
        if "attributes" in region:
            attributes = require_hash(
                region.get("attributes"), f"region {stringify(region.get('name'))} attributes"
            )
            if stringify(attributes.get("kind")) not in ["memory", "mmio"]:
                reject_input(f"region {stringify(region.get('name'))} attributes kind is invalid")
            for field in ["cacheable", "executable", "idempotent"]:
                if not isinstance(lookup(attributes, field), bool):
                    reject_input(
                        f"region {stringify(region.get('name'))} attributes {field} must be boolean"
                    )
        if "implementation" in region:
            implementation = require_hash(
                region.get("implementation"),
                f"region {stringify(region.get('name'))} implementation",
            )
            implemented_size = integer(
                implementation.get("implemented_size"),
                f"region {stringify(region.get('name'))} implemented_size",
            )
            if not (
                implemented_size > 0 and implemented_size <= difference(end_address, start_address)
            ):
                reject_input(f"region {stringify(region.get('name'))} implemented_size is invalid")
    return regions


def validate_paths(paths, masters, regions, targets):
    master_by_name = {entry.get("name"): entry for entry in masters}
    region_by_name = {entry.get("name"): entry for entry in regions}
    target_by_name = {entry.get("name"): entry for entry in targets}
    for path in paths:
        label = f"{stringify(path.get('master'))}->{stringify(path.get('region'))}"
        master = lookup(master_by_name, path.get("master"))
        region = lookup(region_by_name, path.get("region"))
        target = lookup(target_by_name, path.get("target"))
        if not has_value(master):
            reject_input(f"path {label} references unknown master {stringify(path.get('master'))}")
        if not has_value(region):
            reject_input(f"path {label} references unknown region {stringify(path.get('region'))}")
        if not has_value(target):
            reject_input(f"path {label} references unknown target {stringify(path.get('target'))}")
        if path.get("master_index") != master.get("index"):
            reject_input(f"path {label} master index mismatch")
        if path.get("region_index") != region.get("index"):
            reject_input(f"path {label} region index mismatch")
        if path.get("target_index") != target.get("index"):
            reject_input(f"path {label} target index mismatch")
        if region.get("target") != target.get("name"):
            reject_input(f"path {label} region/target mismatch")
        require_array(path.get("bridges"), f"path {label} bridges")
    return paths


def validate_master_access(masters, region_count):
    for master in masters:
        indices = require_array(
            master.get("accessible_region_indices"),
            f"master {stringify(master.get('name'))} accessible_region_indices",
        )
        if indices != unique(sorted_entries(indices)):
            reject_input(
                f"master {stringify(master.get('name'))} accessible regions must be sorted and unique"
            )
        if not all(type(index) is int and 0 <= index <= region_count - 1 for index in indices):
            reject_input(
                f"master {stringify(master.get('name'))} accessible region index is out of range"
            )
    return masters


def validate_configuration_abi(abi):
    require_hash(abi, "configuration_abi")
    for field in ["schema", "address_width", "data_width", "id_value", "version_value"]:
        if not (type(lookup(abi, field)) is int and lookup(abi, field) >= 0):
            reject_input(f"configuration_abi.{field} must be a non-negative integer")
    registers = require_hash(abi.get("registers"), "configuration_abi.registers")
    fields = require_hash(abi.get("fields"), "configuration_abi.fields")
    if not registers:
        reject_input("configuration_abi.registers must not be empty")
    if not fields:
        reject_input("configuration_abi.fields must not be empty")
    if len(unique(list(registers.values()))) != len(registers):
        return reject_input("configuration_abi register addresses must be unique")


def validate_software(software):
    fields = ["xlen", "march", "mabi", "code_model"]
    present = [field for field in fields if field in software]
    if not present:
        return None
    missing = difference(fields, present)
    if missing:
        reject_input(
            f"software architecture contract missing {stringify(','.join(map(stringify, missing)))}"
        )
    xlen = integer(software.get("xlen"), "software.xlen")
    if xlen not in [32, 64]:
        reject_input("software.xlen must be 32 or 64")
    if not stringify(software.get("march")).startswith(f"rv{stringify(xlen)}"):
        reject_input("software.march does not match software.xlen")
    if xlen == 32:
        valid_abis = ["ilp32", "ilp32f", "ilp32d"]
    else:
        valid_abis = ["lp64", "lp64f", "lp64d"]
    if stringify(software.get("mabi")) not in valid_abis:
        reject_input("software.mabi does not match software.xlen")
    if stringify(software.get("code_model")) not in ["medlow", "medany"]:
        return reject_input("software.code_model is invalid")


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


def string_key_copy(value):
    try:
        if isinstance(value, dict):
            result = {}
            for key, entry in items(value):
                result[stringify(key)] = string_key_copy(entry)
            return result
        if isinstance(value, list):
            return [string_key_copy(entry) for entry in value]
        return copy.copy(value)
    except TypeError:
        return value


def reject_input(message):
    raise Error(message)
