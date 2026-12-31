import copy

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    compact_json,
    content_hash,
    delete,
    dig,
    filtered,
    freeze,
    has_value,
    intersection,
    stringify,
)

SCHEMA = 1
COMPUTED_PARAMETERS = [
    "chip_id",
    "soc_version",
    "config_hash_lo",
    "config_hash_hi",
    "boot_addr_lo",
    "boot_addr_hi",
]


def build(*, project, model, provider_instances, system_roles):
    try:
        identity = project["identity"]
        identity_name = dig(system_roles, "system_identity", "instance")
        if not has_value(identity_name):
            fail_identity("simple SoC requires exactly one resolved system_identity instance")
        boot_address = dig(project, "cpu", "reset_vector")
        if type(boot_address) is not int:
            fail_identity("project CPU reset_vector is missing")
        payload = {
            "identity_schema": SCHEMA,
            "project": hardware_project(project),
            "fabric": copy_value(model["fabric"]),
            "masters": copy_value(model["masters"]),
            "targets": copy_value(model["targets"]),
            "regions": copy_value(model["regions"]),
            "islands": copy_value(model["islands"]),
            "interrupts": copy_value(model["interrupts"]),
            "clock_domains": copy_value(model["clock_domains"]),
            "providers": sorted(
                [provider_identity(instance, identity_name) for instance in provider_instances],
                key=lambda instance: instance["name"],
            ),
        }
        sha256 = content_hash(compact_json(canonical(payload)))
        low64 = sha256[-16:]
        result = {
            "schema": SCHEMA,
            "instance": identity_name,
            "chip_id": uint32(identity["chip_id"], "chip_id"),
            "soc_version": uint32(identity["soc_version"], "soc_version"),
            "config_sha256": sha256,
            "config_hash_lo": int(low64[-8:] or 0, 16),
            "config_hash_hi": int(low64[0 : 0 + 8] or 0, 16),
            "boot_address": boot_address,
            "boot_addr_lo": intersection(boot_address, 4294967295),
            "boot_addr_hi": intersection(boot_address >> 32, 4294967295),
        }
        return freeze(result)
    except KeyError as error:
        return fail_identity(f"identity input is missing {stringify(error.args[0])}")


def parameters(identity):
    return {field: identity[field] for field in COMPUTED_PARAMETERS}


def hardware_project(project):
    return copy_value(
        filtered(
            project, lambda key, _value: key not in ["software", "simulation", "preset_provenance"]
        )
    )


def provider_identity(instance, identity_name):
    fields = [
        "name",
        "type",
        "provider",
        "provider_variant",
        "target",
        "protocol",
        "clock_domain",
        "base",
        "size",
        "source_bundle",
        "software_adapter",
        "binding",
        "providers",
        "clock_bindings",
        "reset_bindings",
        "irq_sources",
        "island",
        "local_index",
        "aliases",
    ]
    result = filtered(instance, lambda key, _value: key in fields)
    parameters = copy_value(instance.get("parameters", {}))
    if instance["name"] == identity_name:
        for field in COMPUTED_PARAMETERS:
            delete(parameters, field)
    return {**result, **{"parameters": parameters}}


def canonical(value):
    if isinstance(value, dict):
        return {stringify(key): canonical(value[key]) for key in sorted(value)}
    if isinstance(value, list):
        return [canonical(entry) for entry in value]
    return value


def copy_value(value):
    return copy.deepcopy(value)


def uint32(value, label):
    if not (type(value) is int and 0 <= value <= 4294967295):
        fail_identity(f"{label} must fit 32 bits")
    return value


def fail_identity(message):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E429",
        context="system identity",
        hint="declare one system_identity provider and a fixed 32-bit chip_id/soc_version",
    )
