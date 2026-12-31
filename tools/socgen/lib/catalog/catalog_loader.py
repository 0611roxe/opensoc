import os
import re
from pathlib import Path

import socgen.lib.catalog.catalog_implementation as catalog_implementation
import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    as_dict,
    basename,
    difference,
    dig,
    enumerate_values,
    freeze,
    glob_paths,
    has_value,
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
    values_at,
)

SCHEMA_KEYS = [
    "schema",
    "kind",
    "catalog_version",
    "entry_schema",
    "entry_versions",
    "entry_kinds",
    "protocols",
    "interface_roles",
    "data_widths",
    "id_widths",
    "interrupt_triggers",
    "interrupt_roles",
    "cdc_capabilities",
    "address_pools",
    "clock_domains",
    "provider_roles",
    "optional_provider_roles",
    "provider_catalog",
    "provider_adapters",
    "parameter_types",
    "system_roles",
]
ENTRY_KEYS = [
    "schema",
    "kind",
    "type",
    "version",
    "system_roles",
    "instances",
    "interface",
    "address",
    "region",
    "interrupts",
    "clocking",
    "implementation",
    "parameters",
    "dependencies",
    "conflicts",
]
OPTIONAL_ENTRY_KEYS = ["initiator"]
INSTANCES_KEYS = ["min", "max"]
INTERFACE_KEYS = [
    "role",
    "protocols",
    "data_widths",
    "id_widths",
    "default_protocol",
    "default_data_width",
    "default_id_width",
]
INITIATOR_KEYS = ["protocol", "data_width", "id_width", "clock_domain", "security", "name_suffix"]
ADDRESS_KEYS = ["pool", "default_size", "alignment", "aliases", "discrete_windows"]
REGION_KEYS = ["kind", "cacheable", "executable", "idempotent"]
INTERRUPT_KEYS = ["count", "trigger", "role", "optional"]
CLOCKING_KEYS = ["allowed_domains", "target_local_cdc"]
PARAMETER_KEYS = ["type", "default", "min", "max", "values", "user_visible"]
BINDING_KEYS = [
    "adapter",
    "abi",
    "bus_endpoints",
    "clock_roles",
    "reset_roles",
    "clock_defaults",
    "reset_defaults",
    "interrupt_outputs",
    "external_ports",
    "default_connections",
    "provider_class",
    "composition",
]
BUS_ENDPOINT_KEYS = ["name", "role"]
INTERRUPT_OUTPUT_KEYS = ["name", "trigger", "role"]
EXTERNAL_PORT_KEYS = ["name", "direction", "width"]
DEFAULT_CONNECTION_KEYS = ["kind", "from", "to_type", "to"]
IMPLEMENTATION_KEYS = ["adapter_contract", "software_adapter", "default_variant", "variants"]
IMPLEMENTATION_VARIANT_KEYS = ["providers", "source_bundle"]
IDENTIFIER = re.compile("\\A[a-z][a-z0-9_]*\\Z")


def load_directory(root):
    return load(root)["entries"]


def load(root):
    try:
        schema_path = os.path.join(root, "catalog_schema.yaml")
        schema = load_yaml(schema_path, "catalog schema")
        validate_schema(schema)
        core_root = os.path.join(root, "cores")
        core_schema = os.path.join(root, "core_schema.yaml")
        paths = sorted(
            [
                path
                for path in glob_paths(os.path.join(root, "**", "*.yaml"))
                if not (
                    path == schema_path
                    or path == core_schema
                    or path.startswith(f"{stringify(core_root)}{stringify(os.sep)}")
                )
            ]
        )
        if not paths:
            reject_input("catalog contains no IP entries", context=root)
        entries = {}
        for path in paths:
            entry = load_yaml(path, "catalog entry")
            validate_entry(entry, schema, path)
            type_ = entry["type"]
            if type_ in entries:
                reject_input(f"duplicate catalog type {stringify(type_)}", context=path)
            entries[type_] = entry
        validate_references(entries)
        return freeze(
            {
                "schema": schema["entry_schema"],
                "kind": "socgen_ip_catalog",
                "catalog_version": schema["catalog_version"],
                "entries": as_dict(sorted_entries(entries)),
            }
        )
    except OSError as e:
        return reject_input(f"catalog cannot be read: {stringify(e)}", context=root)


def validate_schema(schema):
    mapping(schema, "catalog schema")
    exact_keys(schema, SCHEMA_KEYS, "catalog schema")
    integer(schema.get("schema"), "catalog schema.schema", minimum=1)
    if schema.get("schema") != 1:
        reject_input("unsupported catalog schema", context="catalog schema.schema")
    if schema.get("kind") != "socgen_ip_catalog_schema":
        reject_input(
            "catalog schema kind must be socgen_ip_catalog_schema", context="catalog schema.kind"
        )
    integer(schema.get("catalog_version"), "catalog schema.catalog_version", minimum=1)
    if schema.get("catalog_version") != 2:
        reject_input("unsupported catalog version", context="catalog schema.catalog_version")
    integer(schema.get("entry_schema"), "catalog schema.entry_schema", minimum=1)
    if schema.get("entry_schema") != 2:
        reject_input("unsupported catalog entry schema", context="catalog schema.entry_schema")
    positive_integer_array(schema.get("entry_versions"), "catalog schema.entry_versions")
    for field in [
        "entry_kinds",
        "protocols",
        "interface_roles",
        "interrupt_triggers",
        "interrupt_roles",
        "cdc_capabilities",
        "address_pools",
        "clock_domains",
        "provider_roles",
        "parameter_types",
    ]:
        identifier_array(lookup(schema, field), f"catalog schema.{field}")
    identifier_array(schema.get("system_roles"), "catalog schema.system_roles")
    positive_width_array(schema.get("data_widths"), "catalog schema.data_widths")
    nonnegative_width_array(schema.get("id_widths"), "catalog schema.id_widths")
    identifier_array(
        schema.get("optional_provider_roles"),
        "catalog schema.optional_provider_roles",
        allow_empty=True,
    )
    required_roles = schema["provider_roles"]
    if sorted_entries(required_roles) != ["rtl", "simulation", "software"]:
        reject_input(
            "catalog provider roles must be rtl, simulation and software",
            context="catalog schema.provider_roles",
        )
    overlap = intersection(required_roles, schema["optional_provider_roles"])
    if overlap:
        reject_input(
            f"provider role is both required and optional: {stringify(','.join(map(stringify, overlap)))}",
            context="catalog schema",
        )
    provider_roles = required_roles + schema["optional_provider_roles"]
    mapping(schema.get("provider_catalog"), "catalog schema.provider_catalog")
    exact_keys(schema.get("provider_catalog"), provider_roles, "catalog schema.provider_catalog")
    for role, providers in items(schema.get("provider_catalog")):
        identifier_array(providers, f"catalog schema.provider_catalog.{stringify(role)}")
    identifier_array(schema.get("provider_adapters"), "catalog schema.provider_adapters")
    return schema


def validate_entry(entry, schema, path):
    label = f"catalog entry {basename(path)}"
    mapping(entry, label)
    unknown_keys(entry, ENTRY_KEYS + OPTIONAL_ENTRY_KEYS, label)
    missing = difference(ENTRY_KEYS, list(entry.keys()))
    if missing:
        reject_input(
            f"missing required fields: {stringify(','.join(map(stringify, missing)))}",
            context=label,
        )
    integer(entry.get("schema"), f"{label}.schema", minimum=1)
    if entry.get("schema") != schema.get("entry_schema"):
        reject_input("entry schema does not match catalog schema", context=f"{label}.schema")
    enum(entry.get("kind"), schema.get("entry_kinds"), f"{label}.kind")
    identifier(entry.get("type"), f"{label}.type")
    expected_type = basename(path, ".yaml")
    if entry.get("type") != expected_type:
        reject_input(
            f"entry type {stringify(entry.get('type'))} does not match filename {stringify(expected_type)}",
            context=f"{label}.type",
        )
    integer(entry.get("version"), f"{label}.version", minimum=1)
    member(entry.get("version"), schema.get("entry_versions"), f"{label}.version")
    enum_array(entry.get("system_roles"), schema.get("system_roles"), f"{label}.system_roles")
    validate_instances(entry.get("instances"), label)
    validate_interface(entry.get("interface"), schema, label)
    if "initiator" in entry:
        validate_initiator(entry.get("initiator"), schema, label)
    validate_address(entry.get("address"), schema, label)
    validate_region(entry.get("region"), label)
    validate_interrupts(entry.get("interrupts"), schema, label)
    validate_clocking(entry.get("clocking"), schema, label)
    validate_implementation(entry.get("implementation"), schema, label, entry)
    validate_parameters(entry.get("parameters"), schema, label)
    identifier_array(entry.get("dependencies"), f"{label}.dependencies", allow_empty=True)
    identifier_array(entry.get("conflicts"), f"{label}.conflicts", allow_empty=True)
    if intersection(entry.get("dependencies"), entry.get("conflicts")):
        reject_input("dependencies and conflicts overlap", context=label)
    if entry.get("type") in entry.get("dependencies") + entry.get("conflicts"):
        reject_input("entry cannot depend on or conflict with itself", context=label)
    entry["implementation_contract"] = catalog_implementation.build(entry)
    return entry


def validate_instances(value, label):
    mapping(value, f"{label}.instances")
    exact_keys(value, INSTANCES_KEYS, f"{label}.instances")
    integer(value.get("min"), f"{label}.instances.min", minimum=0)
    integer(value.get("max"), f"{label}.instances.max", minimum=1)
    if value.get("min") > value.get("max"):
        return reject_input("instances.min exceeds instances.max", context=f"{label}.instances")


def validate_interface(value, schema, label):
    path = f"{label}.interface"
    mapping(value, path)
    exact_keys(value, INTERFACE_KEYS, path)
    enum(value.get("role"), schema.get("interface_roles"), f"{path}.role")
    enum_array(value.get("protocols"), schema.get("protocols"), f"{path}.protocols")
    positive_width_array(value.get("data_widths"), f"{path}.data_widths")
    nonnegative_width_array(value.get("id_widths"), f"{path}.id_widths")
    for width in value.get("data_widths"):
        member(width, schema.get("data_widths"), f"{path}.data_widths")
    for width in value.get("id_widths"):
        member(width, schema.get("id_widths"), f"{path}.id_widths")
    member(value.get("default_protocol"), value.get("protocols"), f"{path}.default_protocol")
    member(value.get("default_data_width"), value.get("data_widths"), f"{path}.default_data_width")
    member(value.get("default_id_width"), value.get("id_widths"), f"{path}.default_id_width")
    if all(
        protocol in ["apb3", "apb4", "axi4_lite", "ahb_lite"] for protocol in value.get("protocols")
    ) and value.get("id_widths") != [0]:
        return reject_input(
            "ID-less protocols must declare exactly id_widths: [0]", context=f"{path}.id_widths"
        )


def validate_initiator(value, schema, label):
    path = f"{label}.initiator"
    mapping(value, path)
    exact_keys(value, INITIATOR_KEYS, path)
    enum(value.get("protocol"), schema.get("protocols"), f"{path}.protocol")
    member(value.get("data_width"), schema.get("data_widths"), f"{path}.data_width")
    member(value.get("id_width"), schema.get("id_widths"), f"{path}.id_width")
    enum(value.get("clock_domain"), schema.get("clock_domains"), f"{path}.clock_domain")
    if value.get("security") not in ["secure", "nonsecure"]:
        reject_input("security must be secure or nonsecure", context=f"{path}.security")
    if not match_pattern(stringify(value.get("name_suffix")), re.compile("\\A_[a-z][a-z0-9_]*\\Z")):
        reject_input(
            "name_suffix must start with an underscore identifier", context=f"{path}.name_suffix"
        )
    if (
        value.get("protocol") in ["apb3", "apb4", "axi4_lite", "ahb_lite"]
        and value.get("id_width") != 0
    ):
        return reject_input(
            "ID-less initiator protocol requires id_width: 0", context=f"{path}.id_width"
        )


def validate_address(value, schema, label):
    path = f"{label}.address"
    mapping(value, path)
    exact_keys(value, ADDRESS_KEYS, path)
    enum(value.get("pool"), schema.get("address_pools"), f"{path}.pool")
    integer(value.get("default_size"), f"{path}.default_size", minimum=1)
    integer(value.get("alignment"), f"{path}.alignment", minimum=1)
    require_boolean(value.get("aliases"), f"{path}.aliases")
    require_boolean(value.get("discrete_windows"), f"{path}.discrete_windows")
    if not power_of_two_ok(value.get("alignment")):
        reject_input("address alignment must be a power of two", context=f"{path}.alignment")
    if value.get("default_size") % value.get("alignment") != 0:
        return reject_input(
            "default_size must be aligned to address alignment", context=f"{path}.default_size"
        )


def validate_interrupts(value, schema, label):
    path = f"{label}.interrupts"
    mapping(value, path)
    exact_keys(value, INTERRUPT_KEYS, path)
    integer(value.get("count"), f"{path}.count", minimum=0)
    enum(value.get("trigger"), schema.get("interrupt_triggers"), f"{path}.trigger")
    enum(value.get("role"), schema.get("interrupt_roles"), f"{path}.role")
    require_boolean(value.get("optional"), f"{path}.optional")
    if value.get("count") == 0 and (value.get("trigger") != "none" or value.get("role") != "none"):
        reject_input("zero interrupt count requires trigger and role none", context=path)
    if value.get("count") > 0 and (value.get("trigger") == "none" or value.get("role") == "none"):
        return reject_input("nonzero interrupt count requires a trigger and role", context=path)


def validate_region(value, label):
    path = f"{label}.region"
    mapping(value, path)
    exact_keys(value, REGION_KEYS, path)
    if value.get("kind") not in ["memory", "mmio"]:
        reject_input("region.kind must be memory or mmio", context=f"{path}.kind")
    for field in ["cacheable", "executable", "idempotent"]:
        require_boolean(lookup(value, field), f"{path}.{field}")
    if value.get("kind") == "mmio" and (value.get("cacheable") or value.get("executable")):
        return reject_input("MMIO region cannot be cacheable or executable", context=path)


def validate_clocking(value, schema, label):
    path = f"{label}.clocking"
    mapping(value, path)
    exact_keys(value, CLOCKING_KEYS, path)
    enum_array(value.get("allowed_domains"), schema.get("clock_domains"), f"{path}.allowed_domains")
    return enum(
        value.get("target_local_cdc"), schema.get("cdc_capabilities"), f"{path}.target_local_cdc"
    )


def validate_providers(value, schema, label):
    path = f"{label}.providers"
    mapping(value, path)
    allowed = schema.get("provider_roles") + schema.get("optional_provider_roles")
    unknown_keys(value, allowed, path)
    missing = difference(schema.get("provider_roles"), list(value.keys()))
    if missing:
        reject_input(
            f"missing required provider roles: {stringify(','.join(map(stringify, missing)))}",
            context=path,
        )
    for role, provider in items(value):
        identifier(provider, f"{path}.{stringify(role)}")
        member(provider, schema["provider_catalog"][role], f"{path}.{stringify(role)}")
    return value


def validate_provider_manifests(value, label):
    path = f"{label}.provider_manifests"
    mapping(value, path)
    unknown_keys(value, ["rtl", "simulation", "fpga"], path)
    for role, manifest in items(value):
        if not (
            isinstance(manifest, str)
            and (not manifest.startswith("/"))
            and manifest.endswith(".yaml")
            and (".." not in split_text(manifest, "/"))
        ):
            reject_input(
                f"{stringify(role)} manifest must be a repository-relative YAML path", context=path
            )
    return value


def validate_implementation(value, schema, label, entry):
    path = f"{label}.implementation"
    mapping(value, path)
    exact_keys(value, IMPLEMENTATION_KEYS, path)
    identifier(value.get("software_adapter"), f"{path}.software_adapter")
    member(
        value.get("software_adapter"),
        dig(schema, "provider_catalog", "software"),
        f"{path}.software_adapter",
    )
    identifier(value.get("default_variant"), f"{path}.default_variant")
    validate_binding(value.get("adapter_contract"), schema, f"{path}.adapter_contract", entry)
    variants = value.get("variants")
    mapping(variants, f"{path}.variants")
    if not variants:
        reject_input("implementation variants must not be empty", context=f"{path}.variants")
    for name, variant in items(variants):
        identifier(name, f"{path}.variant")
        variant_path = f"{path}.variants.{name}"
        mapping(variant, variant_path)
        exact_keys(variant, IMPLEMENTATION_VARIANT_KEYS, variant_path)
        providers = variant.get("providers")
        mapping(providers, f"{stringify(variant_path)}.providers")
        allowed_roles = ["rtl", "simulation"] + schema["optional_provider_roles"]
        unknown_keys(providers, allowed_roles, f"{stringify(variant_path)}.providers")
        missing = difference(["rtl", "simulation"], list(providers.keys()))
        if missing:
            reject_input(
                f"missing required implementation provider roles: {stringify(','.join(map(stringify, missing)))}",
                context=f"{stringify(variant_path)}.providers",
            )
        for role, provider in items(providers):
            identifier(provider, f"{stringify(variant_path)}.providers.{stringify(role)}")
            member(
                provider,
                dig(schema, "provider_catalog", role),
                f"{stringify(variant_path)}.providers.{stringify(role)}",
            )
        identifier(variant.get("source_bundle"), f"{stringify(variant_path)}.source_bundle")
    if value.get("default_variant") not in variants:
        return reject_input("default implementation is not declared", context=path)


def validate_parameters(value, schema, label):
    path = f"{label}.parameters"
    mapping(value, path)
    for name, contract in items(value):
        identifier(name, f"{path} key")
        parameter_path = f"{path}.{name}"
        mapping(contract, parameter_path)
        unknown_keys(contract, PARAMETER_KEYS, parameter_path)
        for required in ["type", "default", "user_visible"]:
            if required not in contract:
                reject_input(
                    f"missing required field {stringify(required)}", context=parameter_path
                )
        enum(
            contract.get("type"), schema.get("parameter_types"), f"{stringify(parameter_path)}.type"
        )
        require_boolean(contract.get("user_visible"), f"{stringify(parameter_path)}.user_visible")
        validate_parameter_contract(contract, parameter_path)
    return value


def validate_binding(value, schema, path, entry):
    mapping(value, path)
    exact_keys(value, BINDING_KEYS, path)
    identifier(value.get("provider_class"), f"{path}.provider_class")
    enum(value.get("composition"), ["basic", "extended"], f"{path}.composition")
    identifier(value.get("adapter"), f"{path}.adapter")
    member(value.get("adapter"), schema.get("provider_adapters"), f"{path}.adapter")
    integer(value.get("abi"), f"{path}.abi", minimum=1)

    def parse_record(record, record_path):
        return enum(record.get("role"), ["target", "initiator"], f"{stringify(record_path)}.role")

    validate_named_records(
        value.get("bus_endpoints"),
        BUS_ENDPOINT_KEYS,
        f"{path}.bus_endpoints",
        callback=parse_record,
    )
    identifier_array(value.get("clock_roles"), f"{path}.clock_roles")
    identifier_array(value.get("reset_roles"), f"{path}.reset_roles")
    validate_role_defaults(
        value.get("clock_defaults"), value.get("clock_roles"), schema, f"{path}.clock_defaults"
    )
    validate_role_defaults(
        value.get("reset_defaults"), value.get("reset_roles"), schema, f"{path}.reset_defaults"
    )

    def parse_record_2(record, record_path):
        enum(
            record.get("trigger"),
            schema.get("interrupt_triggers"),
            f"{stringify(record_path)}.trigger",
        )
        return enum(
            record.get("role"), schema.get("interrupt_roles"), f"{stringify(record_path)}.role"
        )

    validate_named_records(
        value.get("interrupt_outputs"),
        INTERRUPT_OUTPUT_KEYS,
        f"{path}.interrupt_outputs",
        allow_empty=True,
        callback=parse_record_2,
    )

    def parse_record_3(record, record_path):
        enum(
            record.get("direction"),
            ["input", "output", "inout"],
            f"{stringify(record_path)}.direction",
        )
        return integer(record.get("width"), f"{stringify(record_path)}.width", minimum=1)

    validate_named_records(
        value.get("external_ports"),
        EXTERNAL_PORT_KEYS,
        f"{path}.external_ports",
        allow_empty=True,
        callback=parse_record_3,
    )
    validate_default_connections(value.get("default_connections"), f"{path}.default_connections")
    outputs = value.get("interrupt_outputs")
    if len(outputs) != dig(entry, "interrupts", "count"):
        reject_input("binding interrupt output count does not match interrupts.count", context=path)
    if not all(output.get("role") == dig(entry, "interrupts", "role") for output in outputs):
        reject_input("binding interrupt role does not match interrupts.role", context=path)
    roles = [endpoint.get("role") for endpoint in value.get("bus_endpoints")]
    if roles.count("target") != 1:
        reject_input("binding must contain exactly one target endpoint", context=path)
    if "initiator" in entry:
        expected_initiators = 1
    else:
        expected_initiators = 0
    if roles.count("initiator") != expected_initiators:
        return reject_input(
            "binding initiator endpoint count does not match initiator contract", context=path
        )


def validate_role_defaults(value, roles, schema, path):
    mapping(value, path)
    exact_keys(value, roles, path)
    for role, domain in items(value):
        identifier(role, f"{path} key")
        identifier(domain, f"{path}.{stringify(role)}")
        if domain == "instance" or domain in schema["clock_domains"]:
            continue
        reject_input(f"unsupported default domain {domain}", context=f"{path}.{stringify(role)}")
    return value


def validate_default_connections(value, path):
    if not isinstance(value, list):
        reject_input("value must be an array", context=path)

    def parse_value(record, index):
        record_path = f"{path}[{index}]"
        mapping(record, record_path)
        exact_keys(record, DEFAULT_CONNECTION_KEYS, record_path)
        for field in ["kind", "from", "to_type", "to"]:
            identifier(lookup(record, field), f"{stringify(record_path)}.{field}")
        if record.get("kind") not in ["dma_request"]:
            reject_input(
                f"unsupported sideband kind {stringify(record.get('kind'))}",
                context=f"{stringify(record_path)}.kind",
            )
        return values_at(record, "kind", "from", "to_type", "to")

    values_ = [parse_value(record, index) for (record, index) in enumerate_values(value)]
    if len(unique(values_)) != len(values_):
        return reject_input("default connections contain duplicates", context=path)


def validate_named_records(value, keys_, path, *, allow_empty=False, callback=None):
    if not isinstance(value, list):
        reject_input("value must be an array", context=path)
    if not value and (not has_value(allow_empty)):
        reject_input("array must not be empty", context=path)

    def parse_name(record, index):
        record_path = f"{path}[{index}]"
        mapping(record, record_path)
        exact_keys(record, keys_, record_path)
        identifier(record.get("name"), f"{stringify(record_path)}.name")
        callback(record, record_path)
        return record.get("name")

    names = [parse_name(record, index) for (record, index) in enumerate_values(value)]
    if len(unique(names)) != len(names):
        return reject_input("record names contain duplicates", context=path)


def validate_parameter_contract(contract, path):
    if contract.get("type") == "bool":
        exact_keys(contract, ["type", "default", "user_visible"], path)
        return require_boolean(contract.get("default"), f"{path}.default")
    if contract.get("type") == "integer":
        exact_keys(contract, ["type", "default", "min", "max", "user_visible"], path)
        for field in ["default", "min", "max"]:
            integer(lookup(contract, field), f"{path}.{field}")
        if contract.get("min") > contract.get("max"):
            reject_input("integer min exceeds max", context=path)
        if not contract.get("min") <= contract.get("default") <= contract.get("max"):
            return reject_input("integer default is outside min/max", context=f"{path}.default")
    elif contract.get("type") == "enum":
        exact_keys(contract, ["type", "default", "values", "user_visible"], path)
        values_ = contract.get("values")
        if not (isinstance(values_, list) and bool(values_)):
            reject_input("enum values must be a non-empty array", context=f"{path}.values")
        if len(unique(values_)) != len(values_):
            reject_input("enum values contain duplicates", context=f"{path}.values")
        return member(contract.get("default"), values_, f"{path}.default")


def validate_references(entries):
    for type_, entry in items(entries):
        for dependency in entry.get("dependencies"):
            if dependency not in entries:
                reject_input(
                    f"catalog type {stringify(type_)} has unknown dependency {stringify(dependency)}",
                    context=type_,
                )
        for conflict in entry.get("conflicts"):
            if conflict not in entries:
                reject_input(
                    f"catalog type {stringify(type_)} has unknown conflict {stringify(conflict)}",
                    context=type_,
                )
        for connection in dig(
            entry, "implementation_contract", "adapter_contract", "default_connections"
        ):
            peer_type = connection["to_type"]
            if peer_type not in entries:
                reject_input(
                    f"catalog type {stringify(type_)} has unknown connection peer {stringify(peer_type)}",
                    context=type_,
                )
    return entries


def load_yaml(path, label):
    try:
        value = read_yaml_text(Path(path).read_text())
        if value is None:
            reject_input(f"{label} is empty", context=path)
        return value
    except ValueError as e:
        return reject_input(f"{label} YAML is invalid: {stringify(e)}", context=path)


def mapping(value, path):
    if not isinstance(value, dict):
        return reject_input("value must be a map", context=path)


def exact_keys(value, expected, path):
    unknown_keys(value, expected, path)
    missing = difference(expected, list(value.keys()))
    if missing:
        return reject_input(
            f"missing required fields: {stringify(','.join(map(stringify, missing)))}", context=path
        )


def unknown_keys(value, allowed, path):
    unknown = difference(list(value.keys()), allowed)
    if unknown:
        return reject_input(
            f"unknown fields: {stringify(','.join(map(stringify, unknown)))}", context=path
        )


def identifier(value, path):
    if not (isinstance(value, str) and match_pattern(value, IDENTIFIER)):
        return reject_input("value must be a lowercase identifier", context=path)


def identifier_array(value, path, *, allow_empty=False):
    if not isinstance(value, list):
        reject_input("value must be an array", context=path)
    if not value and (not has_value(allow_empty)):
        reject_input("array must not be empty", context=path)
    for element in value:
        identifier(element, path)
    if len(unique(value)) != len(value):
        return reject_input("array contains duplicates", context=path)


def enum_array(value, allowed, path):
    if not (isinstance(value, list) and bool(value)):
        reject_input("value must be a non-empty array", context=path)
    for element in value:
        enum(element, allowed, path)
    if len(unique(value)) != len(value):
        return reject_input("array contains duplicates", context=path)


def positive_width_array(value, path):
    if not (isinstance(value, list) and bool(value)):
        reject_input("value must be a non-empty array", context=path)
    for width in value:
        integer(width, path, minimum=1)
    if not all(power_of_two_ok(width) for width in value):
        reject_input("widths must be powers of two", context=path)
    if len(unique(value)) != len(value):
        return reject_input("array contains duplicates", context=path)


def nonnegative_width_array(value, path):
    if not (isinstance(value, list) and bool(value)):
        reject_input("value must be a non-empty array", context=path)
    for width in value:
        integer(width, path, minimum=0)
    if len(unique(value)) != len(value):
        return reject_input("array contains duplicates", context=path)


def positive_integer_array(value, path):
    if not (isinstance(value, list) and bool(value)):
        reject_input("value must be a non-empty array", context=path)
    for item in value:
        integer(item, path, minimum=1)
    if len(unique(value)) != len(value):
        return reject_input("array contains duplicates", context=path)


def integer(value, path, *, minimum=None):
    if type(value) is not int:
        reject_input("value must be an integer", context=path)
    if minimum and value < minimum:
        return reject_input(f"value must be >= {stringify(minimum)}", context=path)


def require_boolean(value, path):
    if not (value is True or value is False):
        return reject_input("value must be boolean", context=path)


def enum(value, allowed, path):
    if value not in allowed:
        return reject_input(f"unsupported value {inspect_value(value)}", context=path)


def member(value, allowed, path):
    if value not in allowed:
        return reject_input(f"default value {inspect_value(value)} is not supported", context=path)


def power_of_two_ok(value):
    return value > 0 and intersection(value, value - 1) == 0


def reject_input(message, *, context=None):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E422",
        context=context,
        hint="fix the versioned IP Catalog entry; unknown or unsupported capabilities are not accepted",
    )
