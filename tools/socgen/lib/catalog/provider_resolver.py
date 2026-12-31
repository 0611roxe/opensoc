import os
import re
from pathlib import Path

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    as_dict,
    difference,
    filtered,
    flat_map_values,
    freeze,
    group_by,
    has_value,
    inspect_value,
    items,
    lookup,
    parse_int,
    scan,
    stringify,
    unique,
)

MODES = ["synthesis", "simulation"]


def modes(config):
    value = config.get("provider_modes", ["simulation"])
    if not (isinstance(value, list) and bool(value)):
        reject_input("provider_modes is empty or invalid")
    parsed = [stringify(element) for element in value]
    if not all(mode in MODES for mode in parsed):
        reject_input("provider_modes is empty or invalid")
    if len(unique(parsed)) != len(parsed):
        reject_input("provider_modes has duplicates")
    return parsed


def resolve_master_implementations(*, masters, manifests, modes, address_width):

    def build_provider(manifest):
        implementation = manifest.get("master_implementation")
        if has_value(implementation):
            return [manifest["name"], implementation]

    providers = as_dict(
        [
            entry
            for entry in (build_provider(manifest) for manifest in manifests)
            if entry is not None and entry is not False
        ]
    )
    managed_master_names = unique(
        flat_map_values(provider["compatible_masters"] for provider in list(providers.values()))
    )
    missing = [
        master
        for master in masters
        if stringify(master["name"]) in managed_master_names and "implementation" not in master
    ]
    if missing:
        reject_input(
            f"masters require an explicit implementation: {stringify(', '.join(map(stringify, [master['name'] for master in missing])))}"
        )
    requested = [master for master in masters if "implementation" in master]
    if not requested and (not providers):
        return []

    def build_master(master):
        master_name = stringify(master["name"])
        provider_name = stringify(master["implementation"])
        if not provider_name:
            reject_input(f"master {master_name} implementation is empty")
        provider = lookup(providers, provider_name)
        if not has_value(provider):
            reject_input(
                f"master {master_name} implementation {stringify(provider_name)} is undefined"
            )
        if master_name not in provider["compatible_masters"]:
            reject_input(
                f"master {master_name} is unsupported by implementation {stringify(provider_name)}"
            )
        check_contract(
            master_name,
            provider_name,
            "protocol",
            stringify(master["protocol"]),
            provider["protocol"],
        )
        check_contract(
            master_name,
            provider_name,
            "data width",
            integer(master["data_width"]),
            provider["data_width"],
        )
        check_contract(
            master_name,
            provider_name,
            "address width",
            integer(address_width),
            provider["address_width"],
        )
        check_contract(
            master_name,
            provider_name,
            "ID width",
            integer(master["id_width"]),
            provider["id_width"],
        )
        check_contract(
            master_name,
            provider_name,
            "clock domain",
            stringify(master["clock_domain"]),
            provider["clock_domain"],
        )
        missing_modes = difference(modes, provider["modes"])
        if missing_modes:
            reject_input(
                f"master {master_name} implementation {stringify(provider_name)} does not support {stringify(', '.join(map(stringify, missing_modes)))}"
            )

        def build_sources_by_mode(mode):
            sources = unique(
                flat_map_values(
                    group["files"]
                    for group in [
                        group
                        for group in provider["source_groups"]
                        if group["compile"] == "both" or group["compile"] == mode
                    ]
                )
            )
            return [mode, sources]

        sources_by_mode = dict(build_sources_by_mode(mode) for mode in MODES)
        audit_provider(provider_name, provider, sources_by_mode, modes)
        return {
            "master": master_name,
            "provider": provider_name,
            "top_module": provider["top_module"],
            "wrapper_module": provider["wrapper_module"],
            "protocol": provider["protocol"],
            "data_width": provider["data_width"],
            "address_width": provider["address_width"],
            "id_width": provider["id_width"],
            "clock_domain": provider["clock_domain"],
            "reset_polarity": provider["reset_polarity"],
            "modes": provider["modes"],
            "capabilities": provider["capabilities"],
            "defines": {
                stringify(element): item for (element, item) in provider["defines"].items()
            },
            "sources": {stringify(element): item for (element, item) in sources_by_mode.items()},
            "dependencies": provider["dependencies"],
            "manifest": provider["manifest_path"],
            "integration": provider.get("integration"),
            "configuration": provider.get("configuration"),
        }

    results = [build_master(master) for master in requested]
    duplicate_masters = filtered(
        group_by(results, key=lambda entry: entry["master"]),
        lambda _name, entries: len(entries) > 1,
    )
    if duplicate_masters:
        reject_input(
            f"masters have multiple implementation providers: {stringify(', '.join(map(stringify, list(duplicate_masters.keys()))))}"
        )
    return freeze(results)


def check_contract(master_name, provider_name, field, requested, provided):
    if requested == provided:
        return None
    return reject_input(
        f"master {master_name} {field} {inspect_value(requested)} mismatches implementation {stringify(provider_name)} {inspect_value(provided)}"
    )


def audit_provider(name, provider, sources_by_mode, requested_modes):
    selected_sources = unique(flat_map_values(sources_by_mode[mode] for mode in requested_modes))
    text_by_source = {
        path: Path(os.path.join(provider["root"], path)).read_text() for path in selected_sources
    }
    source_text = "\n".join(map(stringify, list(text_by_source.values())))
    for token in provider["required_tokens"]:
        if token not in source_text:
            reject_input(f"implementation {name} required token is absent: {stringify(token)}")
    for token in provider["forbidden_tokens"]:
        offenders = [
            entry
            for entry in (path if token in text else None for (path, text) in items(text_by_source))
            if entry is not None and entry is not False
        ]
        if offenders:
            reject_input(
                f"implementation {name} contains forbidden token {stringify(token)}: {stringify(', '.join(map(stringify, offenders)))}"
            )
    top = provider["top_module"]
    wrapper = provider["wrapper_module"]
    top_count = count_module_definitions(text_by_source, top)
    wrapper_count = count_module_definitions(text_by_source, wrapper)
    if top_count != 1:
        reject_input(
            f"implementation {name} must define {stringify(top)} exactly once, found {stringify(top_count)}"
        )
    if wrapper_count != 1:
        reject_input(
            f"implementation {name} must define {stringify(wrapper)} exactly once, found {stringify(wrapper_count)}"
        )
    for mode in requested_modes:
        if not sources_by_mode[mode]:
            reject_input(f"implementation {name} {mode} source closure is empty")
    return requested_modes


def count_module_definitions(text_by_source, module_name):
    pattern = re.compile(f"\\bmodule\\s+(?:automatic\\s+)?{stringify(re.escape(module_name))}\\b")
    return sum(len(scan(text, pattern)) for text in list(text_by_source.values()))


def integer(value):
    try:
        if type(value) is int:
            return value
        return parse_int(stringify(value), 0)
    except (ValueError, TypeError):
        return reject_input(f"provider contract integer is invalid: {inspect_value(value)}")


def reject_input(message):
    raise diagnostics.Error(message, code="SOCGEN-E310", context="provider resolution")
