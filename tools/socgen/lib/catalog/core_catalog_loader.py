import os
import re
from pathlib import Path

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    as_dict,
    basename,
    difference,
    enumerate_values,
    freeze,
    glob_paths,
    inspect_value,
    intersection,
    items,
    lookup,
    match_pattern,
    read_yaml_text,
    sorted_entries,
    split_text,
    stringify,
    unique,
)

SCHEMA_KEYS = [
    "schema",
    "kind",
    "catalog_version",
    "entry_schema",
    "entry_versions",
    "protocols",
    "data_widths",
    "address_widths",
    "id_widths",
    "interrupt_roles",
    "provider_adapters",
    "provider_modes",
    "error_response_modes",
]
ENTRY_KEYS = [
    "schema",
    "kind",
    "type",
    "version",
    "architecture",
    "endpoint",
    "reset_vector",
    "software_profiles",
    "interrupt_inputs",
    "error_response",
    "binding",
    "providers",
    "parameters",
]
ENDPOINT_KEYS = ["protocol", "data_widths", "address_widths", "id_widths"]
INTERRUPT_KEYS = ["name", "role", "count_per_hart"]
BINDING_KEYS = ["adapter", "abi"]
PARAMETER_KEYS = ["type", "default", "min", "max", "values", "user_visible"]
RESET_VECTOR_KEYS = ["minimum", "maximum", "alignment"]
SOFTWARE_PROFILE_KEYS = ["xlen", "march", "mabi"]
IDENTIFIER = re.compile("\\A[a-z][a-z0-9_]*\\Z")


def load(root):
    try:
        schema_path = os.path.join(root, "core_schema.yaml")
        schema = yaml(schema_path, "core catalog schema")
        exact(schema, SCHEMA_KEYS, "core catalog schema")
        if not (
            schema.get("schema") == 1
            and schema.get("kind") == "socgen_core_catalog_schema"
            and (schema.get("catalog_version") == 1)
            and (schema.get("entry_schema") == 1)
            and (schema.get("entry_versions") == [1])
        ):
            reject_input("unsupported core catalog schema")
        for field in [
            "protocols",
            "interrupt_roles",
            "provider_adapters",
            "provider_modes",
            "error_response_modes",
        ]:
            identifiers(lookup(schema, field), f"core catalog schema.{field}")
        for field in ["data_widths", "address_widths", "id_widths"]:
            integers(lookup(schema, field), f"core catalog schema.{field}")
        entries = {}
        for path in sorted(glob_paths(os.path.join(root, "cores", "*.yaml"))):
            entry = yaml(path, "core catalog entry")
            validate_entry(entry, schema, path)
            type_ = entry["type"]
            if type_ in entries:
                reject_input(f"duplicate core type {stringify(type_)}", context=path)
            entries[type_] = entry
        if not entries:
            reject_input("core catalog contains no entries", context=root)
        return freeze(
            {
                "schema": 1,
                "kind": "socgen_core_catalog",
                "catalog_version": schema["catalog_version"],
                "entries": as_dict(sorted_entries(entries)),
            }
        )
    except OSError as exception:
        return reject_input(f"core catalog cannot be read: {exception}", context=root)


def validate_entry(entry, schema, path):
    label = f"core catalog entry {basename(path)}"
    exact(entry, ENTRY_KEYS, label)
    if not (
        entry.get("schema") == schema.get("entry_schema")
        and entry.get("version") in schema.get("entry_versions")
    ):
        reject_input("core entry schema/version mismatch", context=label)
    if entry.get("kind") != "core":
        reject_input("core entry kind must be core", context=label)
    identifier(entry.get("type"), f"{label}.type")
    if entry.get("type") != basename(path, ".yaml"):
        reject_input("core type must match filename", context=label)
    identifier(entry.get("architecture"), f"{label}.architecture")
    endpoint = entry.get("endpoint")
    exact(endpoint, ENDPOINT_KEYS, f"{label}.endpoint")
    member(endpoint.get("protocol"), schema.get("protocols"), f"{label}.endpoint.protocol")
    for field in ["data_widths", "address_widths", "id_widths"]:
        integers(lookup(endpoint, field), f"{label}.endpoint.{field}")
        unknown = difference(lookup(endpoint, field), lookup(schema, field))
        if unknown:
            reject_input(
                f"unsupported {field}: {stringify(','.join(map(stringify, unknown)))}",
                context=label,
            )
    reset_vector = entry.get("reset_vector")
    exact(reset_vector, RESET_VECTOR_KEYS, f"{label}.reset_vector", optional=["offset"])
    minimum = reset_vector.get("minimum")
    maximum = reset_vector.get("maximum")
    alignment = reset_vector.get("alignment")
    if not all(type(value) is int and value >= 0 for value in [minimum, maximum]):
        reject_input("reset vector range must use non-negative integers", context=label)
    if not minimum <= maximum:
        reject_input("reset vector range is invalid", context=label)
    if not (
        type(alignment) is int and alignment > 0 and (intersection(alignment, alignment - 1) == 0)
    ):
        reject_input("reset vector alignment must be a positive power of two", context=label)
    offset = reset_vector.get("offset", 0)
    if not (type(offset) is int and 0 <= offset <= alignment - 1):
        reject_input("reset vector offset must be within alignment", context=label)
    max_address = (1 << max(endpoint["address_widths"])) - 1
    if maximum > max_address:
        reject_input("reset vector range exceeds endpoint address width", context=label)
    profiles = entry.get("software_profiles")
    if not (isinstance(profiles, list) and bool(profiles)):
        reject_input("software_profiles must be a non-empty array", context=label)
    for profile, index in enumerate_values(profiles):
        profile_label = f"{label}.software_profiles[{index}]"
        exact(profile, SOFTWARE_PROFILE_KEYS, profile_label, optional=["startup", "sources"])
        if "startup" in profile:
            source_path(profile.get("startup"), f"{stringify(profile_label)}.startup")
        if "sources" in profile:
            sources = profile.get("sources")
            if not (
                isinstance(sources, list)
                and bool(sources)
                and (len(unique(sources)) == len(sources))
            ):
                reject_input(
                    "software sources must be a non-empty unique array", context=profile_label
                )
            for path in sources:
                source_path(path, f"{stringify(profile_label)}.sources")
        if profile.get("xlen") not in [32, 64]:
            reject_input("software profile XLEN must be 32 or 64", context=profile_label)
        if not (
            isinstance(profile.get("march"), str)
            and profile.get("march").startswith(f"rv{stringify(profile.get('xlen'))}")
        ):
            reject_input("software profile MARCH must match XLEN", context=profile_label)
        if not (isinstance(profile.get("mabi"), str) and bool(profile.get("mabi"))):
            reject_input("software profile MABI must be a non-empty string", context=profile_label)
    if len(unique([profile["xlen"] for profile in profiles])) != len(profiles):
        reject_input("software profile XLEN values have duplicates", context=label)
    interrupts = entry.get("interrupt_inputs")
    if not isinstance(interrupts, list):
        reject_input("interrupt_inputs must be an array", context=label)

    def parse_name(interrupt, index):
        field = f"{label}.interrupt_inputs[{index}]"
        exact(interrupt, INTERRUPT_KEYS, field)
        identifier(interrupt.get("name"), f"{field}.name")
        member(interrupt.get("role"), schema.get("interrupt_roles"), f"{field}.role")
        positive_integer(interrupt.get("count_per_hart"), f"{field}.count_per_hart")
        return interrupt.get("name")

    names = [parse_name(interrupt, index) for (interrupt, index) in enumerate_values(interrupts)]
    if len(unique(names)) != len(names):
        reject_input("interrupt input names have duplicates", context=label)
    member(
        entry.get("error_response"), schema.get("error_response_modes"), f"{label}.error_response"
    )
    binding = entry.get("binding")
    exact(binding, BINDING_KEYS, f"{label}.binding")
    member(binding.get("adapter"), schema.get("provider_adapters"), f"{label}.binding.adapter")
    positive_integer(binding.get("abi"), f"{label}.binding.abi")
    providers = entry.get("providers")
    if not isinstance(providers, dict):
        reject_input("providers must be a map", context=label)
    unknown_modes = difference(list(providers.keys()), schema.get("provider_modes"))
    if unknown_modes:
        reject_input(
            f"unknown provider modes: {stringify(','.join(map(stringify, unknown_modes)))}",
            context=label,
        )
    for mode, manifest in items(providers):
        if not (
            isinstance(manifest, str)
            and (not manifest.startswith("/"))
            and manifest.endswith(".yaml")
            and (".." not in split_text(manifest, "/"))
        ):
            reject_input(
                f"provider {mode} manifest must be a repository-relative YAML path", context=label
            )
    parameters = entry.get("parameters")
    if not isinstance(parameters, dict):
        reject_input("parameters must be a map", context=label)
    for name, contract in items(parameters):
        identifier(name, f"{label}.parameters key")
        if not isinstance(contract, dict):
            reject_input("parameter contract must be a map", context=label)
        unknown = difference(list(contract.keys()), PARAMETER_KEYS)
        if unknown:
            reject_input(
                f"unknown parameter fields: {stringify(','.join(map(stringify, unknown)))}",
                context=name,
            )
        if not all(field in contract for field in ["type", "default", "user_visible"]):
            reject_input("parameter contract is incomplete", context=name)
        if not isinstance(contract.get("user_visible"), bool):
            reject_input("parameter user_visible must be boolean", context=name)
        validate_parameter(contract, name)
    xlen_contract = parameters.get("xlen")
    supported_xlens = xlen_contract and xlen_contract.get("values", [xlen_contract.get("default")])
    if not (
        supported_xlens
        and sorted([profile["xlen"] for profile in profiles]) == sorted_entries(supported_xlens)
    ):
        return reject_input("software profile XLEN differs from core xlen parameter", context=label)


def validate_parameter(contract, name):
    if contract.get("type") == "integer":
        if not all(type(lookup(contract, field)) is int for field in ["min", "max"]):
            reject_input("integer parameter requires min/max", context=name)
        if not (
            type(contract.get("default")) is int
            and contract.get("min") <= contract.get("default") <= contract.get("max")
        ):
            return reject_input("integer parameter default is outside min/max", context=name)
    elif contract.get("type") == "enum":
        values_ = contract.get("values")
        if not (
            isinstance(values_, list)
            and bool(values_)
            and (len(unique(values_)) == len(values_))
            and (contract.get("default") in values_)
        ):
            return reject_input("enum parameter values are invalid", context=name)
    else:
        return reject_input(
            f"unsupported parameter type {stringify(contract.get('type'))}", context=name
        )


def yaml(path, label):
    try:
        value = read_yaml_text(Path(path).read_text())
        if not isinstance(value, dict):
            reject_input(f"{label} must be a map", context=path)
        return value
    except ValueError as exception:
        return reject_input(f"{label} YAML is invalid: {exception}", context=path)


def exact(value, keys_, context, *, optional=None):
    if optional is None:
        optional = []
    if not isinstance(value, dict):
        reject_input("value must be a map", context=context)
    unknown = difference(difference(list(value.keys()), keys_), optional)
    missing = difference(keys_, list(value.keys()))
    if unknown:
        reject_input(
            f"unknown fields: {stringify(','.join(map(stringify, unknown)))}", context=context
        )
    if missing:
        return reject_input(
            f"missing fields: {stringify(','.join(map(stringify, missing)))}", context=context
        )


def identifier(value, context):
    if not (isinstance(value, str) and match_pattern(value, IDENTIFIER)):
        return reject_input("value must be a lowercase identifier", context=context)


def source_path(value, context):
    if not (
        isinstance(value, str)
        and bool(value)
        and (not value.startswith("/"))
        and (".." not in split_text(value, "/"))
    ):
        return reject_input("software source must be a repository-relative path", context=context)


def identifiers(value, context):
    if not (isinstance(value, list) and bool(value)):
        reject_input("value must be a non-empty array", context=context)
    for entry in value:
        identifier(entry, context)
    if len(unique(value)) != len(value):
        return reject_input("array contains duplicates", context=context)


def integers(value, context):
    if not (
        isinstance(value, list)
        and bool(value)
        and all(type(entry) is int and entry >= 0 for entry in value)
    ):
        reject_input("value must be a non-empty integer array", context=context)
    if len(unique(value)) != len(value):
        return reject_input("array contains duplicates", context=context)


def positive_integer(value, context):
    if not (type(value) is int and value > 0):
        return reject_input("value must be a positive integer", context=context)


def member(value, allowed, context):
    if value not in allowed:
        return reject_input(f"unsupported value {inspect_value(value)}", context=context)


def reject_input(message, *, context="core catalog"):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E426",
        context=context,
        hint="fix the versioned core Catalog entry or select a compatible CPU provider",
    )
