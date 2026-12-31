"""Record stable hardware indices, assignments and configuration fingerprints."""

import os
from pathlib import Path

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    as_dict,
    content_hash,
    dig,
    file_hash,
    glob_paths,
    has_value,
    items,
    lookup,
    read_yaml_text,
    sorted_entries,
    stringify,
    subset,
    translate,
    unique,
    yaml_text,
)

ALLOCATION_SCHEMA = 1


def digest(value):
    return content_hash(yaml_text(value))


def sha256(path):
    return file_hash(path)


def load_yaml(path, label):
    try:
        return read_yaml_text(Path(path).read_text())
    except ValueError as exception:
        return reject_input(
            f"invalid YAML in {label}: {stringify(lookup(stringify(exception).splitlines(True), 0).strip())}",
            code="SOCGEN-E423",
        )


def relative(root, path):
    return translate(stringify(os.path.relpath(Path(path), Path(root))), "\\", "/")


def reject_input(message, *, code="SOCGEN-E424"):
    raise diagnostics.Error(message, code=code, context="project resolution")


def allocation_lock(
    *,
    root,
    project_path,
    project,
    catalog,
    platform_profile,
    source_bundles,
    base_sources,
    address_result,
    interrupt_result,
    config,
    provider_instances,
    master_instance,
    system_roles,
    system_identity,
):
    target_indices = {name: entry["index"] for (name, entry) in items(config["targets"])}
    master_indices = {entry["name"]: entry["index"] for entry in config["masters"]}
    region_indices = {entry["name"]: entry["index"] for entry in config["regions"]}
    island_indices = {
        name: {peripheral: index for index, peripheral in enumerate(island["peripherals"])}
        for (name, island) in items(config["islands"])
    }
    catalog_sources = sorted(glob_paths(os.path.join(root, "soc", "catalog", "**", "*.yaml")))

    def build_fragment_contract(instance):
        seed = subset(
            instance,
            "name",
            "type",
            "provider",
            "target",
            "protocol",
            "clock_domain",
            "base",
            "size",
            "provider_variant",
            "source_bundle",
            "software_adapter",
            "parameters",
            "binding",
            "providers",
            "provider_manifests",
            "clock_bindings",
            "reset_bindings",
            "irq_sources",
            "island",
            "local_index",
            "aliases",
        )
        return [
            instance["name"],
            {
                "adapter": dig(instance, "binding", "adapter"),
                "adapter_abi": dig(instance, "binding", "abi"),
                "provider": instance["provider"],
                "seed_sha256": digest(seed),
            },
        ]

    fragment_contracts = dict(
        build_fragment_contract(instance)
        for instance in sorted_entries(provider_instances, key=lambda instance: instance["name"])
    )
    if has_value(master_instance):
        master_seed = subset(master_instance, "name", "type", "provider", "parameters", "binding")
        fragment_contracts["core"] = {
            "adapter": dig(master_instance, "binding", "adapter"),
            "adapter_abi": dig(master_instance, "binding", "abi"),
            "provider": master_instance["provider"],
            "seed_sha256": digest(master_seed),
        }
    return {
        "allocation_schema": ALLOCATION_SCHEMA,
        "project": relative(root, project_path),
        "project_sha256": sha256(project_path),
        "base_profile": project["base_profile"],
        "platform_profile": {
            "name": platform_profile["name"],
            "schema": platform_profile["schema"],
            "version": platform_profile["version"],
            "sha256": sha256(platform_profile["source"]),
            "schema_sha256": sha256(platform_profile["schema_source"]),
        },
        "base_sources": as_dict([[relative(root, path), sha256(path)] for path in base_sources]),
        "catalog_version": catalog["catalog_version"],
        "catalog_sources": as_dict(
            [[relative(root, path), sha256(path)] for path in catalog_sources]
        ),
        "source_bundle_catalog": {
            "schema": source_bundles["schema"],
            "source": relative(root, source_bundles["source"]),
            "sha256": sha256(source_bundles["source"]),
        },
        "allocator": {
            "address_strategy": dig(address_result, "lock", "strategy"),
            "interrupt_strategy": dig(interrupt_result, "lock", "strategy"),
            "deletion_policy": "retain_address_irq_compact_local_with_abi_change",
        },
        "address": address_result["lock"],
        "interrupt": interrupt_result["lock"],
        "resolved_addresses": {
            entry["name"]: subset(entry, "start", "end", "target")
            for entry in sorted_entries(config["regions"], key=lambda entry: entry["name"])
        },
        "resolved_interrupts": {
            entry["name"]: subset(entry, "source", "owner", "trigger")
            for entry in sorted_entries(config["interrupts"], key=lambda entry: entry["name"])
        },
        "fragment_contracts": fragment_contracts,
        "system_roles": system_roles,
        "system_identity": system_identity,
        "adapter_contract": {
            "fabric": subset(
                config["fabric"],
                "protocol",
                "data_width",
                "local_id_width",
                "target_id_width",
                "clock_domain",
            ),
            "masters": [
                subset(entry, "name", "protocol", "data_width", "id_width", "clock_domain")
                for entry in sorted_entries(config["masters"], key=lambda entry: entry["name"])
            ],
            "targets": [
                {
                    **subset(entry, "protocol", "data_width", "id_width", "clock_domain", "cdc"),
                    **{"name": name},
                }
                for (name, entry) in sorted_entries(config["targets"])
            ],
        },
        "software_abi": subset(
            project["software"],
            "profile",
            "workload",
            "xlen",
            "march",
            "mabi",
            "image_base",
            "stress_iterations",
            "stress_seed",
        ),
        "regression_contract": subset(
            project["simulation"],
            "default_simulator",
            "timeout_cycles",
            "reset_cycles",
            "master_expectations",
        ),
        "indices": {
            "masters": master_indices,
            "targets": target_indices,
            "regions": region_indices,
            "island_peripherals": island_indices,
        },
    }


def load_allocation_lock(path):
    value = load_yaml(path, "allocation lock")
    if not isinstance(value, dict):
        reject_input("allocation lock must be a map", code="SOCGEN-E424")
    if value.get("allocation_schema") != ALLOCATION_SCHEMA:
        reject_input("unsupported allocation lock schema", code="SOCGEN-E424")
    for field in ["address", "interrupt", "indices"]:
        if not isinstance(lookup(value, field), dict):
            reject_input(f"allocation lock is missing {field}", code="SOCGEN-E424")
    return value


def empty_lock():
    return {
        "allocation_schema": ALLOCATION_SCHEMA,
        "address": {},
        "interrupt": {},
        "fragment_contracts": {},
        "system_roles": {},
        "system_identity": {},
        "resolved_addresses": {},
        "resolved_interrupts": {},
        "adapter_contract": {},
        "software_abi": {},
        "regression_contract": {},
        "indices": {"masters": {}, "targets": {}, "regions": {}, "island_peripherals": {}},
    }


def diff(old_lock, new_lock):
    if old_lock.get("project", None) is None:
        return {"status": "new", "changed": True, "changes": ["initial allocation"]}
    changes = []
    categories = {
        "address": "address",
        "resolved_addresses": "address",
        "interrupt": "irq",
        "resolved_interrupts": "irq",
        "indices": "local_slot_or_index",
        "fragment_contracts": "provider_abi",
        "system_roles": "system_role",
        "system_identity": "system_identity",
        "platform_profile": "platform_profile",
        "source_bundle_catalog": "source_bundle",
        "adapter_contract": "adapter_chain",
        "software_abi": "software_abi",
        "regression_contract": "regression_tier",
    }
    for field, category in items(categories):
        if lookup(old_lock, field) != lookup(new_lock, field):
            changes.append(category)
    changes = unique(changes)
    return {
        "status": "unchanged" if not changes else "changed",
        "changed": bool(changes),
        "changes": changes,
    }
