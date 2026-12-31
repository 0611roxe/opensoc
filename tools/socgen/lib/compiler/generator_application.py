"""Orchestrate input validation, planning, IR emission and generation receipts."""

import copy
import os
import re
import sys
from pathlib import Path

import socgen.lib.artifacts.source_inventory as source_inventory_module
import socgen.lib.catalog.provider_resolver as provider_resolver
import socgen.lib.compiler.artifact_emission_service as artifact_emission_service
import socgen.lib.compiler.compiler as compiler
import socgen.lib.compiler.resolved_ir as resolved_ir_module
import socgen.lib.compiler.soc_ir as soc_ir
import socgen.lib.compiler.structural_emission_service as structural_emission_service
import socgen.lib.contracts.cfg_abi as cfg_abi_module
import socgen.lib.contracts.verification_settings as verification_settings_module
import socgen.lib.diagnostics as diagnostics
import socgen.lib.emitters.filelist_emitter as filelist_emitter
import socgen.lib.planning.capability_planner as capability_planner
import socgen.lib.planning.fabric_budget as fabric_budget_module
import socgen.lib.planning.source_closure_planner as source_closure_planner
import socgen.lib.planning.topology_planner as topology_planner
import socgen.lib.project.resource_allocator as resource_allocator
from socgen.lib.compiler.config_values import (
    array_value,
    fail_config,
    integer,
    map_value,
    name_value,
    relative_path,
    stringify_keys,
)
from socgen.lib.compiler.integration_profiles import resolve_integration_profiles
from socgen.lib.compiler.manifest_loader import load_ip_manifests
from socgen.lib.support import (
    absolute_path,
    as_dict,
    capture2e,
    compact,
    content_hash,
    deduplicate,
    difference,
    dig,
    enumerate_values,
    file_hash,
    filtered,
    flat_map_values,
    grep,
    has_value,
    index_of,
    items,
    lookup,
    read_yaml_text,
    replace_text,
    sliding_windows,
    sorted_entries,
    stringify,
    translate,
    unique,
    yaml_text,
)

ROOT = str(Path(__file__).resolve().parents[4])
GENERATOR_COMPONENTS = sorted(
    str(path.relative_to(ROOT))
    for pattern in (
        "tools/socgen/socgen.py",
        "tools/socgen/lib/**/*.py",
        "tools/socgen/artifacts/generate_cfg_abi.py",
        "tools/socgen/artifacts/validate_simulation_contract.py",
        "tools/socgen/artifacts/verify_firmware_elf.py",
        "tools/platforms/**/*.py",
        "soc/software_providers.yaml",
        "tools/socgen/runtime/build_riscv_firmware.sh",
        "sim/tb/socgen/socgen_tb_*.sv",
    )
    for path in Path(ROOT).glob(pattern)
)
PROJECT_GENERATOR_COMPONENTS = GENERATOR_COMPONENTS
CFG_ABI_PATH = os.path.join(ROOT, "soc/ip/registers/ocn_cfg_registers.yaml")


def sha256(path):
    return file_hash(path)


def generator_components(profile):
    if profile == "project":
        return PROJECT_GENERATOR_COMPONENTS
    if profile == "fabric_component":
        return unique(GENERATOR_COMPONENTS)
    return fail_config(f"unsupported generator profile {profile}", code="SOCGEN-E701")


def generator_digest(components):

    def build_content(path):
        absolute = os.path.join(ROOT, path)
        if not os.path.isfile(absolute):
            fail_config(f"generator component does not exist: {path}", code="SOCGEN-E701")
        return f"{path}\x00{stringify(sha256(absolute))}\n"

    content = "".join(map(stringify, [build_content(path) for path in sorted_entries(components)]))
    return content_hash(content)


def yaml_dump(value):
    return replace_text(yaml_text(value), re.compile("\\A---\\s*\\n"), "", 1)


def validate_endpoints(config):
    masters = resource_allocator.array(
        array_value(config.get("masters"), "masters"), label="masters"
    )
    if not masters:
        fail_config("at least one master is required")
    master_names = [name_value(entry.get("name"), "master.name") for entry in masters]
    if len(unique(master_names)) != len(master_names):
        fail_config("master names must be unique")
    for master, index in enumerate_values(masters):
        map_value(master, f"master[{index}]")
        protocol = stringify(master.get("protocol"))
        width = integer(master.get("data_width"), f"master {master_names[index]}.data_width")
        id_width = integer(master.get("id_width"), f"master {master_names[index]}.id_width")
        if protocol not in ["axi4", "ahb_lite"]:
            fail_config(f"master {master_names[index]} has unsupported protocol {protocol}")
        if width not in [32, 64]:
            fail_config(f"master {master_names[index]} has invalid data width")
        if id_width < 0:
            fail_config(f"master {master_names[index]} has invalid id width")
        if not stringify(master.get("clock_domain")):
            fail_config(f"master {master_names[index]} is missing clock_domain")
    targets = resource_allocator.mapping(
        map_value(config.get("targets"), "targets"), label="targets"
    )
    if not targets:
        fail_config("at least one target is required")
    target_names = [name_value(name, "target.name") for name in list(targets.keys())]
    for name, target in items(targets):
        map_value(target, f"target {name}")
        protocol = stringify(target.get("protocol"))
        width = integer(target.get("data_width"), f"target {name}.data_width")
        id_width = integer(target.get("id_width") or 0, f"target {name}.id_width")
        if protocol not in ["axi4", "apb3", "apb4", "ahb_lite"]:
            fail_config(f"target {name} has unsupported protocol {protocol}")
        if width not in [32, 64]:
            fail_config(f"target {name} has invalid data width")
        if id_width < 0:
            fail_config(f"target {name} has invalid id width")
        if not stringify(target.get("clock_domain")):
            fail_config(f"target {name} is missing clock_domain")
        if protocol in ["apb3", "apb4", "ahb_lite"] and width != 32:
            fail_config(f"target {name}: {protocol} must be 32-bit")
    return masters, master_names, targets, target_names


def bind_target_providers(adapter_catalog, backend, ip_manifests, target_names, targets):
    provider_by_target = {}
    if has_value(adapter_catalog):
        for manifest in ip_manifests:
            for binding in manifest.get("target_bindings"):
                target_name = binding.get("target")
                if target_name not in targets:
                    fail_config(
                        f"IP manifest {stringify(manifest.get('name'))} binds undefined target {target_name}"
                    )
                if target_name in provider_by_target:
                    fail_config(f"target {target_name} has multiple IP manifest providers")
                provider_by_target[target_name] = [manifest.get("name"), binding]
        for target_name in target_names:
            provider = lookup(provider_by_target, target_name)
            if (
                provider
                and adapter_catalog
                and (not has_value(lookup(provider, 1).get("capabilities")))
                and ("provider_class" in targets[target_name])
            ):
                requested_class = name_value(
                    targets[target_name].get("provider_class"),
                    f"target {target_name}.provider_class",
                )

                def build_match(manifest):
                    provider_class = next(
                        (
                            entry
                            for entry in manifest.get("provider_classes", [])
                            if entry.get("name") == requested_class
                        ),
                        None,
                    )
                    if has_value(provider_class):
                        return [manifest.get("name"), provider_class]

                matches = [
                    entry
                    for entry in (build_match(manifest) for manifest in ip_manifests)
                    if entry is not None and entry is not False
                ]
                if not matches:
                    fail_config(
                        f"target {target_name} provider class {stringify(requested_class)} is undefined"
                    )
                if len(matches) > 1:
                    fail_config(
                        f"target {target_name} provider class {stringify(requested_class)} is ambiguous"
                    )
                (class_manifest, provider_class) = lookup(matches, 0)
                target = targets[target_name]
                if stringify(target.get("protocol")) not in provider_class.get("protocols"):
                    fail_config(
                        f"target {target_name} protocol is unsupported by provider class {stringify(requested_class)}"
                    )
                if integer(
                    target.get("data_width"), f"target {target_name}.data_width"
                ) not in provider_class.get("data_widths"):
                    fail_config(
                        f"target {target_name} width is unsupported by provider class {stringify(requested_class)}"
                    )
                lookup(provider, 1)["capabilities"] = provider_class.get("capabilities")
                lookup(provider, 1)["provider_class"] = requested_class
                provider[0] = (
                    f"{stringify(lookup(provider, 0))}+{stringify(class_manifest)}:{stringify(requested_class)}"
                )
            if not has_value(provider) and "provider_class" in targets[target_name]:
                requested_class = name_value(
                    targets[target_name].get("provider_class"),
                    f"target {target_name}.provider_class",
                )

                def build_match_2(manifest):
                    provider_class = next(
                        (
                            entry
                            for entry in manifest.get("provider_classes", [])
                            if entry.get("name") == requested_class
                        ),
                        None,
                    )
                    if has_value(provider_class):
                        return [manifest.get("name"), provider_class]

                matches = [
                    entry
                    for entry in (build_match_2(manifest) for manifest in ip_manifests)
                    if entry is not None and entry is not False
                ]
                if not matches:
                    fail_config(
                        f"target {target_name} provider class {stringify(requested_class)} is undefined"
                    )
                if len(matches) > 1:
                    fail_config(
                        f"target {target_name} provider class {stringify(requested_class)} is ambiguous"
                    )
                (provider_name, provider_class) = lookup(matches, 0)
                target = targets[target_name]
                if stringify(target.get("protocol")) not in provider_class.get("protocols"):
                    fail_config(
                        f"target {target_name} protocol is unsupported by provider class {stringify(requested_class)}"
                    )
                if integer(
                    target.get("data_width"), f"target {target_name}.data_width"
                ) not in provider_class.get("data_widths"):
                    fail_config(
                        f"target {target_name} width is unsupported by provider class {stringify(requested_class)}"
                    )
                binding = {
                    "target": target_name,
                    "protocol": stringify(target.get("protocol")),
                    "data_width": integer(
                        target.get("data_width"), f"target {target_name}.data_width"
                    ),
                    "clock_domain": stringify(target.get("clock_domain")),
                    "fabric_port": target_name,
                    "fabric_index": None,
                    "instance_module": provider_class.get("instance_module"),
                    "integration_owner": provider_class.get("integration_owner"),
                    "capabilities": provider_class.get("capabilities"),
                    "provider_class": requested_class,
                }
                provider = [f"{stringify(provider_name)}:{stringify(requested_class)}", binding]
                provider_by_target[target_name] = provider
            if not has_value(provider):
                fail_config(
                    f"{stringify(backend)} target {target_name} has no IP manifest provider"
                )
            (provider_name, binding) = provider
            target = targets[target_name]
            if binding.get("protocol") != stringify(target.get("protocol")):
                fail_config(
                    f"target {target_name} protocol mismatches IP manifest {stringify(provider_name)}"
                )
            if binding.get("data_width") != integer(
                target.get("data_width"), f"target {target_name}.data_width"
            ):
                fail_config(
                    f"target {target_name} width mismatches IP manifest {stringify(provider_name)}"
                )
            if binding.get("clock_domain") != stringify(target.get("clock_domain")):
                fail_config(
                    f"target {target_name} clock domain mismatches IP manifest {stringify(provider_name)}"
                )
            if adapter_catalog and (not has_value(binding.get("capabilities"))):
                fail_config(
                    f"target {target_name} provider {stringify(provider_name)} lacks capability contract"
                )
    return provider_by_target


def resolve_domains_and_masters(
    adapter_catalog,
    address_width,
    backend,
    config,
    fabric_clock_domain,
    ip_manifests,
    masters,
    provider_by_target,
    target_names,
    targets,
):
    clock_domains = map_value(config.get("clock_domains"), "clock_domains")
    for name, domain in items(clock_domains):
        map_value(domain, f"clock_domain {name}")
        if not stringify(domain.get("clock")):
            fail_config(f"clock_domain {name} is missing clock")
        if not stringify(domain.get("reset")):
            fail_config(f"clock_domain {name} is missing reset")
    known_domains = [stringify(element) for element in list(clock_domains.keys())]
    fabric_emission_enabled = backend in ["composition", "generic_fabric", "typed_fabric"]
    if has_value(fabric_emission_enabled):
        if fabric_clock_domain not in known_domains:
            fail_config(f"fabric refers to unknown clock_domain {stringify(fabric_clock_domain)}")
    for entry in masters + list(targets.values()):
        domain = stringify(entry.get("clock_domain"))
        if domain not in known_domains:
            fail_config(f"unknown clock_domain {domain}")
    provider_modes = provider_resolver.modes(config)
    master_implementations = provider_resolver.resolve_master_implementations(
        masters=masters, manifests=ip_manifests, modes=provider_modes, address_width=address_width
    )
    if has_value(adapter_catalog):
        for target_name in target_names:
            (provider_name, binding) = provider_by_target[target_name]
            target = targets[target_name]
            capabilities = binding["capabilities"]
            endpoint = {
                "name": target_name,
                "direction": "target",
                "protocol": stringify(target.get("protocol")),
                "data_width": integer(target.get("data_width"), f"target {target_name}.data_width"),
                "id_width": integer(target.get("id_width") or 0, f"target {target_name}.id_width"),
                "clock_domain": stringify(target.get("clock_domain")),
                "reset_owner": stringify(
                    clock_domains[stringify(target.get("clock_domain"))].get("source", "soc")
                ),
                "isolation": target.get("isolation", False) is True,
                "transaction": map_value(
                    target.get("transaction", {}), f"target {target_name}.transaction"
                ),
            }
            requested = capability_planner.endpoint_capabilities(endpoint)
            if endpoint.get("id_width") not in capabilities.get("id_widths"):
                fail_config(
                    f"target {target_name} ID width is unsupported by provider {stringify(provider_name)}"
                )
            missing_bursts = difference(
                requested.get("burst_types"), capabilities.get("burst_types")
            )
            if missing_bursts:
                fail_config(
                    f"target {target_name} burst types are unsupported by provider {stringify(provider_name)}: {stringify(','.join(map(stringify, missing_bursts)))}"
                )
            if requested.get("max_burst_length") > capabilities.get("max_burst_length"):
                fail_config(
                    f"target {target_name} burst length exceeds provider {stringify(provider_name)}"
                )
            if requested.get("max_outstanding") > capabilities.get("max_outstanding"):
                fail_config(
                    f"target {target_name} outstanding exceeds provider {stringify(provider_name)}"
                )
            if requested.get("ordering") != capabilities.get("ordering"):
                fail_config(
                    f"target {target_name} ordering mismatches provider {stringify(provider_name)}"
                )
            if requested.get("posted_write") and (not has_value(capabilities.get("posted_write"))):
                fail_config(
                    f"target {target_name} posted write is unsupported by provider {stringify(provider_name)}"
                )
            if requested.get("response") != capabilities.get("response"):
                fail_config(
                    f"target {target_name} response semantics mismatch provider {stringify(provider_name)}"
                )
            if requested.get("reset_owner") != capabilities.get("reset_owner"):
                fail_config(
                    f"target {target_name} reset owner mismatches provider {stringify(provider_name)}"
                )
            if requested.get("isolation") and (not has_value(capabilities.get("isolation"))):
                fail_config(
                    f"target {target_name} isolation is unsupported by provider {stringify(provider_name)}"
                )
            missing_modes = difference(provider_modes, capabilities.get("modes"))
            if missing_modes:
                fail_config(
                    f"target {target_name} provider {stringify(provider_name)} lacks modes: {stringify(','.join(map(stringify, missing_modes)))}"
                )
    return (
        clock_domains,
        known_domains,
        fabric_emission_enabled,
        provider_modes,
        master_implementations,
    )


def resolve_regions(address_width, config, master_names, target_names):
    regions = resource_allocator.array(
        array_value(config.get("regions"), "regions"), label="regions"
    )
    if not regions:
        fail_config("at least one region is required")
    region_names = [name_value(entry.get("name"), "region.name") for entry in regions]
    if len(unique(region_names)) != len(region_names):
        fail_config("region names must be unique")
    target_set = dict.fromkeys(target_names, True)
    master_set = dict.fromkeys(master_names, True)

    def build_region_data(region, index):
        map_value(region, f"region[{index}]")
        name = lookup(region_names, index)
        target = name_value(region.get("target"), f"region {name}.target")
        if not has_value(lookup(target_set, target)):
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
            if not has_value(lookup(master_set, master)):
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
        reference_map_file = os.path.join(ROOT, reference_map_path)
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
    return regions, region_names, target_set, region_data, reference_map_path


def plan_paths(
    adapter_catalog,
    config,
    fabric_clock_domain,
    fabric_width,
    local_id_width,
    master_names,
    masters,
    region_data,
    target_id_width,
    target_names,
    targets,
):
    master_by_name = {
        lookup(master_names, index): master for (master, index) in enumerate_values(masters)
    }
    region_by_name = {region.get("name"): region for region in region_data}

    def build_expected_path(region):
        return [[master, region.get("name")] for master in region.get("access")]

    expected_paths = sorted(flat_map_values(build_expected_path(region) for region in region_data))
    path_planning = stringify(config.get("path_planning", "explicit"))
    if path_planning not in ["explicit", "capability"]:
        fail_config(f"unsupported path_planning {stringify(path_planning)}")
    if path_planning == "capability":
        if not has_value(adapter_catalog):
            fail_config("path_planning capability requires adapter_catalog")
        if "bridges" in config:
            fail_config("path_planning capability forbids explicit bridges")
        if "paths" in config:
            fail_config("path_planning capability forbids explicit paths")
        bridge_data = []
        planner_fabric_for_paths = {
            "data_width": fabric_width,
            "local_id_width": local_id_width,
            "target_id_width": target_id_width,
            "clock_domain": fabric_clock_domain,
        }

        def build_master_chain(master, index):
            endpoint = {
                "name": lookup(master_names, index),
                "direction": "ingress",
                "protocol": stringify(master.get("protocol")),
                "data_width": integer(
                    master.get("data_width"),
                    f"master {master_names[index]}.data_width",
                ),
                "id_width": integer(
                    master.get("id_width"),
                    f"master {master_names[index]}.id_width",
                ),
                "clock_domain": stringify(master.get("clock_domain")),
                "force_cdc": master.get("cdc", False) is True,
            }
            try:
                return [
                    lookup(master_names, index),
                    capability_planner.plan_ingress(
                        adapter_catalog, endpoint, planner_fabric_for_paths
                    ).get("chain"),
                ]
            except capability_planner.Error as error:
                return fail_config(stringify(error))

        master_chains = dict(
            build_master_chain(master, index) for (master, index) in enumerate_values(masters)
        )

        def build_target_chain(name):
            target = targets[name]
            endpoint = {
                "name": name,
                "direction": "target",
                "protocol": stringify(target.get("protocol")),
                "data_width": integer(target.get("data_width"), f"target {name}.data_width"),
                "id_width": integer(target.get("id_width") or 0, f"target {name}.id_width"),
                "clock_domain": stringify(target.get("clock_domain")),
                "force_cdc": target.get("cdc", False) is True,
            }
            try:
                return [
                    name,
                    capability_planner.plan_target(
                        adapter_catalog, endpoint, planner_fabric_for_paths
                    ).get("chain"),
                ]
            except capability_planner.Error as error:
                return fail_config(stringify(error))

        target_chains = dict(build_target_chain(name) for name in target_names)

        def build_path_data(master_name, region_name):
            region = region_by_name[region_name]
            chain = [
                *[entry for entry in master_chains[master_name] if entry != "direct"],
                "normalized_axi_fabric",
                *[entry for entry in target_chains[region.get("target")] if entry != "direct"],
            ]
            cdc_seen = any("cdc" in entry for entry in chain)
            master_domain = stringify(master_by_name[master_name].get("clock_domain"))
            target = targets[region.get("target")]
            cdc_required = (
                master_domain != fabric_clock_domain
                or stringify(target.get("clock_domain")) != fabric_clock_domain
                or master_by_name[master_name].get("cdc", False) is True
                or (target.get("cdc", False) is True)
            )
            if cdc_required and (not has_value(cdc_seen)):
                fail_config(f"auto path {master_name}->{stringify(region_name)} lacks required CDC")
            return {
                "master": master_name,
                "region": region_name,
                "target": region.get("target"),
                "bridges": chain,
                "cdc": cdc_seen,
                "cdc_required": cdc_required,
            }

        path_data = [
            build_path_data(master_name, region_name)
            for (master_name, region_name) in items(expected_paths)
        ]
    else:
        bridges = map_value(config["bridges"], "bridges")
        if not bridges:
            fail_config("at least one bridge is required")

        def build_bridge_data(name, bridge):
            bridge_name = name_value(name, "bridge.name")
            map_value(bridge, f"bridge {stringify(bridge_name)}")
            from_protocol = stringify(bridge.get("from_protocol"))
            to_protocol = stringify(bridge.get("to_protocol"))
            from_width = integer(
                bridge.get("from_width"), f"bridge {stringify(bridge_name)}.from_width"
            )
            to_width = integer(bridge.get("to_width"), f"bridge {stringify(bridge_name)}.to_width")
            if from_protocol not in ["axi4", "ahb_lite"]:
                fail_config(f"bridge {stringify(bridge_name)} has unsupported input protocol")
            if to_protocol not in ["axi4", "apb3", "apb4", "ahb_lite"]:
                fail_config(f"bridge {stringify(bridge_name)} has unsupported output protocol")
            if not (from_width in [32, 64] and to_width in [32, 64]):
                fail_config(f"bridge {stringify(bridge_name)} has invalid width")
            if to_protocol in ["apb3", "apb4", "ahb_lite"] and to_width != 32:
                fail_config(
                    f"bridge {stringify(bridge_name)}: {stringify(to_protocol)} output must be 32-bit"
                )
            return {
                "name": bridge_name,
                "from_protocol": from_protocol,
                "to_protocol": to_protocol,
                "from_width": from_width,
                "to_width": to_width,
                "cdc": bridge.get("cdc", False) is True,
            }

        bridge_data = [build_bridge_data(name, bridge) for (name, bridge) in items(bridges)]
        bridge_by_name = {bridge.get("name"): bridge for bridge in bridge_data}
        paths = array_value(config["paths"], "paths")
        seen_paths = {}

        def build_path_data_2(path, index):
            map_value(path, f"path[{index}]")
            master_name = name_value(path.get("master"), f"path[{index}].master")
            region_name = name_value(path.get("region"), f"path[{index}].region")
            if master_name not in master_by_name:
                fail_config(f"path refers to unknown master {master_name}")
            if region_name not in region_by_name:
                fail_config(f"path refers to unknown region {stringify(region_name)}")
            key = (master_name, region_name)
            if has_value(lookup(seen_paths, key)):
                fail_config(f"duplicate path {master_name}->{stringify(region_name)}")
            seen_paths[key] = True
            region = region_by_name[region_name]
            if master_name not in region.get("access"):
                fail_config(
                    f"path {master_name}->{stringify(region_name)} is not permitted by region access"
                )
            chain = [
                name_value(bridge, "path.bridge")
                for bridge in array_value(
                    path.get("bridges"), f"path {master_name}->{stringify(region_name)}.bridges"
                )
            ]
            if not chain:
                fail_config(f"path {master_name}->{stringify(region_name)} has no bridge")
            protocol = stringify(master_by_name[master_name].get("protocol"))
            width = integer(
                master_by_name[master_name].get("data_width"), f"master {master_name}.data_width"
            )
            cdc_seen = False
            for bridge_name in chain:
                bridge = lookup(bridge_by_name, bridge_name)
                if not has_value(bridge):
                    fail_config(
                        f"path {master_name}->{stringify(region_name)} refers to unknown bridge {stringify(bridge_name)}"
                    )
                if bridge.get("from_protocol") != protocol:
                    fail_config(
                        f"path {master_name}->{stringify(region_name)} protocol mismatch at {stringify(bridge_name)}"
                    )
                if bridge.get("from_width") != width:
                    fail_config(
                        f"path {master_name}->{stringify(region_name)} width mismatch at {stringify(bridge_name)}"
                    )
                protocol = bridge.get("to_protocol")
                width = bridge.get("to_width")
                if not cdc_seen:
                    cdc_seen = bridge.get("cdc")
            target = targets[region.get("target")]
            if protocol != stringify(target.get("protocol")):
                fail_config(
                    f"path {master_name}->{stringify(region_name)} does not reach target protocol"
                )
            if width != integer(
                target.get("data_width"), f"target {stringify(region.get('target'))}.data_width"
            ):
                fail_config(
                    f"path {master_name}->{stringify(region_name)} does not reach target width"
                )
            master_domain = stringify(master_by_name[master_name].get("clock_domain"))
            target_domain = stringify(target.get("clock_domain"))
            cdc_required = master_domain != target_domain or target.get("cdc", False) is True
            if cdc_required and (not has_value(cdc_seen)):
                fail_config(f"path {master_name}->{stringify(region_name)} lacks required CDC")
            return {
                "master": master_name,
                "region": region_name,
                "target": region.get("target"),
                "bridges": chain,
                "cdc": cdc_seen,
                "cdc_required": cdc_required,
            }

        path_data = [build_path_data_2(path, index) for (path, index) in enumerate_values(paths)]
        if sorted_entries(list(k) for k in seen_paths) != expected_paths:
            fail_config("paths do not cover every permitted master-to-region access")
    return bridge_data, path_data, path_planning


def resolve_islands_and_interrupts(
    address_width, config, known_domains, region_data, region_names, target_set, targets
):
    islands = map_value(config.get("islands", {}), "islands")

    def build_island_data(name, island):
        map_value(island, f"island {name}")
        protocol = stringify(island.get("protocol"))
        target = name_value(island.get("target"), f"island {name}.target")
        if protocol not in ["apb3", "apb4"]:
            fail_config(f"island {name} has unsupported protocol {protocol}")
        if not has_value(lookup(target_set, target)):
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


def validate_backend(
    adapter_catalog,
    backend,
    fabric_width,
    local_id_width,
    master_names,
    masters,
    region_data,
    target_id_width,
    target_names,
    targets,
):
    if backend == "composition":
        required_masters = ["core", "debug", "dma0"]
        required_targets = ["dsram", "sdram", "ahb_window", "apb_sys", "apb_slow"]
        if sorted_entries(master_names) != sorted_entries(required_masters):
            fail_config("composition backend requires the core/debug/dma0 master set")
        if sorted_entries(target_names) != sorted_entries(required_targets):
            fail_config(
                "composition backend requires the dsram/sdram/ahb_window/apb_sys/apb_slow target set"
            )
        if not (
            [
                stringify(masters[index_of(master_names, name)].get("protocol"))
                for name in required_masters
            ]
            == ["axi4", "axi4", "ahb_lite"]
            and [
                integer(
                    masters[index_of(master_names, name)].get("data_width"),
                    "composition master width",
                )
                for name in required_masters
            ]
            == [64, 32, 32]
        ):
            fail_config("composition backend requires AXI64/AXI32/AHB-Lite ingress protocols")
        if [
            [
                stringify(targets[name].get("protocol")),
                integer(targets[name].get("data_width"), f"target {name}.data_width"),
            ]
            for name in required_targets
        ] != [["axi4", 32], ["axi4", 64], ["ahb_lite", 32], ["apb4", 32], ["apb3", 32]]:
            fail_config("composition backend requires AXI32/AXI64/AHB32/APB4/APB3 target contracts")
        required_target_id_width = local_id_width + (len(masters) - 1).bit_length()
        if target_id_width != required_target_id_width:
            fail_config(
                f"composition fabric.target_id_width must be {stringify(required_target_id_width)} for {len(masters)} masters"
            )
    if backend == "generic_fabric":
        if len(masters) > 8:
            fail_config("generic fabric planner supports at most 8 masters")
        if len(targets) > 16:
            fail_config("generic fabric planner supports at most 16 targets")
        if len(region_data) > 32:
            fail_config("generic fabric planner supports at most 32 regions")
        required_target_id_width = local_id_width + (len(masters) - 1).bit_length()
        if target_id_width != required_target_id_width:
            fail_config(
                f"generic_fabric fabric.target_id_width must be {stringify(required_target_id_width)} for {len(masters)} masters"
            )
        for master, index in enumerate_values(masters):
            if not (
                stringify(master.get("protocol")) == "axi4"
                and integer(
                    master.get("data_width"),
                    f"master {master_names[index]}.data_width",
                )
                == fabric_width
                and (
                    integer(
                        master.get("id_width"),
                        f"master {master_names[index]}.id_width",
                    )
                    == local_id_width
                )
            ):
                fail_config(
                    f"generic_fabric master {master_names[index]} must already be normalized AXI{stringify(fabric_width)}/ID{stringify(local_id_width)}"
                )
        for name, target in items(targets):
            if not (
                stringify(target.get("protocol")) == "axi4"
                and integer(target.get("data_width"), f"target {name}.data_width") == fabric_width
                and (integer(target.get("id_width"), f"target {name}.id_width") == target_id_width)
            ):
                fail_config(
                    f"generic_fabric target {name} must expose normalized AXI{stringify(fabric_width)}/ID{stringify(target_id_width)}"
                )
    if backend == "typed_fabric":
        if not has_value(adapter_catalog):
            fail_config("typed fabric planner requires adapter_catalog")
        if len(masters) > 8:
            fail_config("typed fabric planner supports at most 8 masters")
        if len(targets) > 16:
            fail_config("typed fabric planner supports at most 16 targets")
        if len(region_data) > 32:
            fail_config("typed fabric planner supports at most 32 regions")
        required_target_id_width = local_id_width + (len(masters) - 1).bit_length()
        if target_id_width != required_target_id_width:
            fail_config(
                f"typed_fabric fabric.target_id_width must be {stringify(required_target_id_width)} for {len(masters)} masters"
            )


def select_integration_profiles(clock_domains, interrupt_data, ip_manifests, options, targets):
    def build_integration_profile(manifest):
        if not has_value(manifest.get("integration_profile")):
            return None
        profile = manifest.get("integration_profile")
        declared_target_bindings = flat_map_values(
            entry.get("target_bindings")
            for entry in [entry for entry in ip_manifests if not entry.get("integration_profile")]
        )
        for binding in profile.get("target_bindings"):
            target = lookup(targets, binding.get("target"))
            if not has_value(target):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} binds undefined target {stringify(binding.get('target'))}"
                )
            if stringify(target.get("protocol")) != binding.get("protocol"):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} target {stringify(binding.get('target'))} protocol mismatch"
                )
            if integer(
                target.get("data_width"), f"target {stringify(binding.get('target'))}.data_width"
            ) != binding.get("data_width"):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} target {stringify(binding.get('target'))} width mismatch"
                )
            if stringify(target.get("clock_domain")) != binding.get("clock_domain"):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} target {stringify(binding.get('target'))} clock mismatch"
                )
            if not any(
                stringify(domain.get("reset")) == binding.get("reset_signal")
                for domain in list(clock_domains.values())
            ):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} target {stringify(binding.get('target'))} reset signal is not declared"
                )
            declared = next(
                (
                    entry
                    for entry in declared_target_bindings
                    if entry.get("target") == binding.get("target")
                ),
                None,
            )
            if has_value(declared):
                if declared.get("fabric_port") != binding.get("fabric_port"):
                    fail_config(
                        f"integration profile {stringify(manifest.get('name'))} target {stringify(binding.get('target'))} fabric port mismatch"
                    )
                if declared.get("fabric_index") != binding.get("fabric_index"):
                    fail_config(
                        f"integration profile {stringify(manifest.get('name'))} target {stringify(binding.get('target'))} fabric index mismatch"
                    )
        for binding in profile.get("irq_bindings"):
            interrupt = next(
                (entry for entry in interrupt_data if entry.get("source") == binding.get("source")),
                None,
            )
            if not has_value(interrupt):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} IRQ {stringify(binding.get('name'))} source {stringify(binding.get('source'))} is not declared"
                )
            if interrupt.get("owner") != binding.get("owner"):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} IRQ {stringify(binding.get('name'))} owner mismatch"
                )
            if interrupt.get("clock_domain") != binding.get("clock_domain"):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} IRQ {stringify(binding.get('name'))} clock mismatch"
                )
            if interrupt.get("plic_target") != binding.get("plic_target"):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} IRQ {stringify(binding.get('name'))} PLIC target mismatch"
                )
        for binding in profile.get("clock_reset_bindings"):
            domain = lookup(clock_domains, binding.get("domain"))
            if not has_value(domain):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} clock domain {stringify(binding.get('domain'))} is not declared"
                )
            if stringify(domain.get("clock")) != binding.get("clock"):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} clock {stringify(binding.get('domain'))} mismatch"
                )
            if stringify(domain.get("reset")) != binding.get("reset"):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} reset {stringify(binding.get('domain'))} mismatch"
                )
            if stringify(domain.get("source", "")) != binding.get("source"):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} clock source {stringify(binding.get('domain'))} mismatch"
                )
        for binding in profile.get("clock_constraints"):
            if not any(
                clock.get("domain") == binding.get("domain")
                for clock in profile.get("clock_reset_bindings")
            ):
                fail_config(
                    f"integration profile {stringify(manifest.get('name'))} clock constraint {stringify(binding.get('domain'))} is not declared"
                )
        return profile

    integration_profiles = [
        entry
        for entry in (build_integration_profile(manifest) for manifest in ip_manifests)
        if entry is not None and entry is not False
    ]
    if has_value(options.get("resolve_profile")):
        resolved_integration_profiles = resolve_integration_profiles(ROOT, integration_profiles)
    else:
        resolved_integration_profiles = []
    return integration_profiles, resolved_integration_profiles


def validate_software(backend, config, region_data):
    software = map_value(config["software"], "software")
    software_paths = [
        software.get("linker"),
        software.get("startup"),
        *array_value(software.get("sources", []), "software.sources"),
    ]
    if backend == "topology_only" and (not difference(list(software.keys()), ["image_base"])):
        software_paths = []
    software_paths = [relative_path(path) for path in software_paths]
    image_base = integer(software["image_base"], "software.image_base")
    image_region = next(
        (
            entry
            for entry in region_data
            if image_base >= entry.get("start") and image_base < entry.get("end")
        ),
        None,
    )
    if not has_value(image_region):
        fail_config("software.image_base 0x%08x is not contained in a region" % (image_base,))
    return software, software_paths


def main(argv):
    cfg_abi = None
    compiler_input = compiler.prepare(argv, root=ROOT, cwd=os.getcwd())
    if isinstance(compiler_input, compiler.Request):
        options = as_dict(compiler_input)
    else:
        options = as_dict(compiler_input.request)
    if has_value(options.get("verify")):
        verification_result = compiler.VerifyStage.call(
            compiler_input,
            root=ROOT,
            component_resolver=generator_components,
            generator_digest=generator_digest,
            sha256=sha256,
        )
        print(
            f"SOCGEN_VERIFY_PASS config={stringify(verification_result.config)} outputs={stringify(verification_result.outputs)} sources={stringify(verification_result.sources)}"
        )
        return
    config_path = compiler_input.config_path
    input_kind = compiler_input.input_kind
    allocation_lock_path = compiler_input.request.allocation_lock
    config = compiler_input.config
    config_source_paths = compiler_input.config_sources
    source_overrides = {}
    source_aliases = {}
    if input_kind == "project_spec":
        project_source = translate(
            stringify(os.path.relpath(Path(config_path), Path(ROOT))), "\\", "/"
        )
        source_aliases[project_source] = "project.yaml"
        source_overrides["project.yaml"] = config_path
        if has_value(allocation_lock_path):
            allocation_lock_source = translate(
                stringify(os.path.relpath(Path(allocation_lock_path), Path(ROOT))), "\\", "/"
            )
            source_aliases[allocation_lock_source] = "allocation_lock.yaml"
            source_overrides["allocation_lock.yaml"] = allocation_lock_path
    config_source_paths = sorted(
        unique([source_aliases.get(path, path) for path in config_source_paths])
    )
    active_generator_profile = compiler_input.generator_profile
    active_generator_components = generator_components(active_generator_profile)
    schema = compiler_input.schema
    config_name = compiler_input.config_name
    backend = compiler_input.backend
    adapter_catalog_path = None
    adapter_catalog = None
    if "adapter_catalog" in config:
        adapter_catalog_path = relative_path(config.get("adapter_catalog"))
        try:
            adapter_catalog = capability_planner.load(os.path.join(ROOT, adapter_catalog_path))
        except capability_planner.Error as error:
            fail_config(stringify(error))
    verification_settings = verification_settings_module.resolve(config)
    verification = verification_settings.verification
    platform = verification_settings.platform
    runtime_iterations = verification_settings.runtime_iterations
    runtime_profile = verification_settings.runtime_profile
    runtime_config_features = verification_settings.runtime_config_features
    clock_ratios = verification_settings.clock_ratios
    random_phase = verification_settings.random_phase
    reset_matrix = verification_settings.reset_matrix
    fifo_states = verification_settings.fifo_states
    qos_enabled = verification_settings.qos_enabled
    qos_policy = verification_settings.qos_policy
    qos_levels = verification_settings.qos_levels
    qos_aging_cycles = verification_settings.qos_aging_cycles
    qos_runtime_config = verification_settings.qos_runtime_config
    manifest_paths = array_value(config["ip_manifests"], "ip_manifests")
    if backend in ["typed_fabric", "generic_fabric", "composition"]:
        builtin = "soc/ip/cdc_por.yaml"
        manifest_paths = [builtin] + difference(manifest_paths, [builtin])
    ip_manifests = load_ip_manifests(ROOT, manifest_paths)
    fabric = map_value(config.get("fabric"), "fabric")
    fabric_width = integer(fabric.get("data_width"), "fabric.data_width")
    address_width = integer(fabric.get("address_width"), "fabric.address_width")
    local_id_width = integer(fabric.get("local_id_width"), "fabric.local_id_width")
    target_id_width = integer(fabric.get("target_id_width"), "fabric.target_id_width")
    fabric_clock_domain = stringify(fabric.get("clock_domain", "fabric"))
    if fabric_width not in [32, 64]:
        fail_config("fabric.data_width must be 32 or 64")
    if address_width != 32:
        fail_config("fabric.address_width must be 32")
    if not local_id_width > 0:
        fail_config("fabric.local_id_width must be positive")
    if target_id_width < local_id_width:
        fail_config("fabric.target_id_width must be >= local_id_width")
    masters, master_names, targets, target_names = validate_endpoints(config)
    provider_by_target = bind_target_providers(
        adapter_catalog, backend, ip_manifests, target_names, targets
    )
    (
        clock_domains,
        known_domains,
        fabric_emission_enabled,
        provider_modes,
        master_implementations,
    ) = resolve_domains_and_masters(
        adapter_catalog,
        address_width,
        backend,
        config,
        fabric_clock_domain,
        ip_manifests,
        masters,
        provider_by_target,
        target_names,
        targets,
    )
    regions, region_names, target_set, region_data, reference_map_path = resolve_regions(
        address_width, config, master_names, target_names
    )
    bridge_data, path_data, path_planning = plan_paths(
        adapter_catalog,
        config,
        fabric_clock_domain,
        fabric_width,
        local_id_width,
        master_names,
        masters,
        region_data,
        target_id_width,
        target_names,
        targets,
    )
    island_data, peripheral_data, interrupt_data = resolve_islands_and_interrupts(
        address_width, config, known_domains, region_data, region_names, target_set, targets
    )
    validate_backend(
        adapter_catalog,
        backend,
        fabric_width,
        local_id_width,
        master_names,
        masters,
        region_data,
        target_id_width,
        target_names,
        targets,
    )
    integration_profiles, resolved_integration_profiles = select_integration_profiles(
        clock_domains, interrupt_data, ip_manifests, options, targets
    )
    software, software_paths = validate_software(backend, config, region_data)
    filelists = map_value(config.get("filelists", {}), "filelists")
    integration_sources = [
        relative_path(path)
        for path in array_value(filelists.get("integration", []), "filelists.integration")
    ]

    def build_configuration_input(path):
        value = relative_path(path)
        return source_aliases.get(value, value)

    configuration_inputs = [
        build_configuration_input(path)
        for path in array_value(config.get("configuration_inputs", []), "configuration_inputs")
    ]
    source_project_schema = integer(
        dig(config, "project_resolution", "project_schema") or schema,
        "project_resolution.project_schema",
    )
    emit_analysis_synthesis = (
        source_project_schema == 2
        and bool(master_implementations)
        and all("synthesis" in implementation["modes"] for implementation in master_implementations)
    )
    if has_value(emit_analysis_synthesis):
        source_inventory_modes = unique(provider_modes + ["synthesis"])
    else:
        source_inventory_modes = provider_modes
    use_cfg = (
        backend != "topology_only" or dig(config, "features", "runtime_config", "enabled") is True
    )
    if use_cfg and (not os.path.isfile(CFG_ABI_PATH)):
        fail_config("the selected backend needs an external configuration ABI")
    source_inventory = source_inventory_module.build(
        root=ROOT,
        software_paths=software_paths,
        integration_sources=integration_sources,
        config_sources=config_source_paths,
        ip_manifests=ip_manifests,
        master_implementations=master_implementations,
        provider_modes=source_inventory_modes,
        configuration_inputs=configuration_inputs,
        generator_components=active_generator_components,
        reference_map=reference_map_path,
        adapter_catalog=adapter_catalog_path,
        source_overrides=source_overrides,
        extra_sources=[
            "tools/socgen/artifacts/generate_cfg_abi.py",
            "soc/ip/registers/ocn_cfg_registers.yaml",
        ]
        if has_value(use_cfg)
        else [],
    )
    all_sources = source_inventory["paths"]
    if has_value(use_cfg):
        cfg_abi = cfg_abi_module.load(CFG_ABI_PATH)

    def build_normalized(manifest):
        entry = {
            "name": manifest.get("name"),
            "path": manifest.get("path"),
            "kind": manifest.get("kind"),
            "interfaces": manifest.get("interfaces"),
            "clocks": manifest.get("clocks"),
            "resets": manifest.get("resets"),
            "sources": manifest.get("sources"),
            "provider_classes": [
                stringify_keys(provider) for provider in manifest.get("provider_classes", [])
            ],
            "target_bindings": [
                {
                    "target": binding.get("target"),
                    "protocol": binding.get("protocol"),
                    "data_width": binding.get("data_width"),
                    "clock_domain": binding.get("clock_domain"),
                    "fabric_port": binding.get("fabric_port"),
                    "fabric_index": binding.get("fabric_index"),
                    "instance_module": binding.get("instance_module"),
                    "integration_owner": binding.get("integration_owner"),
                    "capabilities": stringify_keys(binding.get("capabilities"))
                    if has_value(binding.get("capabilities"))
                    else None,
                }
                for binding in manifest.get("target_bindings")
            ],
        }
        if manifest.get("include_dirs", []):
            entry["include_dirs"] = manifest.get("include_dirs")
        if has_value(manifest.get("profile_dependencies")):
            entry["profile_dependencies"] = manifest.get("profile_dependencies")
        if has_value(manifest.get("integration_profile")):
            entry["integration_profile"] = manifest.get("integration_profile")
        if has_value(manifest.get("master_implementation")):
            implementation = filtered(
                manifest.get("master_implementation"), lambda key, _value: key != "root"
            )
            entry["master_implementation"] = stringify_keys(implementation)
        return entry

    normalized = {
        "schema": schema,
        "name": config_name,
        "backend": backend,
        "config_sources": config_source_paths,
        "adapter_catalog": adapter_catalog_path,
        "provider_modes": provider_modes,
        "master_implementations": master_implementations,
        "path_planning": path_planning,
        "project_resolution": stringify_keys(config.get("project_resolution", {})),
        "features": {
            "cdc": {
                "clock_ratios": clock_ratios,
                "random_phase": random_phase,
                "reset_matrix": reset_matrix,
                "fifo_states": fifo_states,
            },
            "qos": {
                "enabled": qos_enabled,
                "policy": qos_policy,
                "levels": qos_levels,
                "aging_cycles": qos_aging_cycles,
                "runtime_config": qos_runtime_config,
            },
            "runtime_config": stringify_keys(runtime_config_features),
        },
        "platform": platform,
        "fabric": fabric,
        "masters": masters,
        "targets": targets,
        "bridges": bridge_data,
        "regions": region_data,
        "paths": path_data,
        "islands": island_data,
        "peripherals": peripheral_data,
        "interrupts": interrupt_data,
        "clock_domains": clock_domains,
        "ip_manifests": [build_normalized(manifest) for manifest in ip_manifests],
        "software": software,
        "configuration_abi": {
            "schema": cfg_abi.schema,
            "address_width": cfg_abi.address_width,
            "data_width": cfg_abi.data_width,
            "id_value": cfg_abi.id_value,
            "version_value": cfg_abi.version_value,
            "registers": cfg_abi.registers,
            "fields": cfg_abi.fields,
        }
        if has_value(cfg_abi)
        else {},
        "filelists": {"integration": integration_sources},
    }
    normalized["integration_profile_resolution"] = resolved_integration_profiles
    if has_value(reference_map_path):
        normalized["reference_map"] = reference_map_path
    resolved_model = compiler.ResolveStage.call(normalized, input_=compiler_input)
    normalized = resolved_model.normalized
    if has_value(options.get("check")):
        print(
            f"SOCGEN_CHECK_PASS config={config_name} masters={len(masters)} targets={len(targets)} regions={len(regions)} sources={len(all_sources)}"
        )
        return
    out_dir = absolute_path(
        options.get("out") or os.path.join(ROOT, "build", "socgen", config_name), os.getcwd()
    )
    compiler.PublishStage.prepare(out_dir)
    generated_dir = os.path.join(out_dir, "generated")
    compiler.PublishStage.prepare(generated_dir)
    if input_kind == "project_spec":
        compiler.PublishStage.write(
            os.path.join(out_dir, "project.yaml"), Path(config_path).read_bytes()
        )
    if has_value(allocation_lock_path):
        compiler.PublishStage.write(
            os.path.join(out_dir, "allocation_lock.yaml"), Path(allocation_lock_path).read_bytes()
        )
    config_digest = content_hash(yaml_dump(normalized))
    component_digest = generator_digest(active_generator_components)
    try:
        (revision, status) = capture2e("git", "-C", ROOT, "rev-parse", "HEAD")
        if status == 0:
            _value_20 = revision.strip()
        else:
            _value_20 = "unknown"
    except OSError:
        _value_20 = "unknown"
    git_commit = _value_20
    try:
        (version, status) = capture2e("verilator", "--version")
        if status == 0:
            _value_21 = stringify(lookup(version.splitlines(True), 0)).strip()
        else:
            _value_21 = "not_found"
    except OSError:
        _value_21 = "not_found"
    verilator_version = _value_21
    relative_inputs = list(source_inventory["digests"].items())
    header_name = f"{config_name}.h"
    irq_header_name = f"{config_name}_irq.h"
    linker_fragment_name = f"{config_name}_memory.ldh"
    linker_script_name = f"{config_name}_linker.ld"
    dts_name = f"{config_name}.dtsi"
    cfg_driver_header_name = f"{config_name}_ocn_cfg.h"
    cfg_driver_source_name = f"{config_name}_ocn_cfg.c"
    wrapper_name = None
    extra_wrapper_names = []
    fabric_plan_name = None
    fabric_plan = None
    planning = compiler.PlanningResult(model=resolved_model)
    if backend in ["composition", "generic_fabric", "typed_fabric"]:
        fabric_plan_name = "fabric_plan.yaml"
        try:
            planning = compiler.PlanStage.call(
                model=resolved_model,
                adapter_catalog=adapter_catalog,
                runtime_iterations=runtime_iterations,
                typed_runtime=verification.get("typed_runtime", backend == "typed_fabric") is True,
                runtime_profile=runtime_profile,
            )
            fabric_plan = planning.fabric_plan
        except topology_planner.Error as error:
            fail_config(f"topology planning failed: {error}", code="SOCGEN-E410")
        compiler.PublishStage.write(
            os.path.join(generated_dir, fabric_plan_name), yaml_dump(fabric_plan)
        )
    try:
        resolved_ir = compiler.IrBuildStage.call(planning=planning)
    except soc_ir.Error as error:
        fail_config(f"resolved IR mismatch: {error}")
    structural_emission = structural_emission_service.call(
        resolved_ir,
        fabric_backend=fabric_emission_enabled,
        emit_typed_chain=adapter_catalog is not None,
    )
    resolved_ir = structural_emission["resolved_ir"]
    for name, contents in items(structural_emission["files"]):
        compiler.PublishStage.write(os.path.join(generated_dir, name), contents)
    structural_names = structural_emission["names"]
    typed_chain_smoke_name = structural_names.get("typed_chain_smoke_name")
    typed_chain_wrapper_names = list(structural_names["typed_chain_wrapper_names"])
    project_provider_design_names = list(structural_names["project_provider_design_names"])
    project_provider_simulation_names = list(structural_names["project_provider_simulation_names"])
    project_provider_simulation_sources = list(
        structural_names["project_provider_simulation_sources"]
    )
    project_provider_artifact_names = list(structural_names["project_provider_artifact_names"])
    fabric_template_name = structural_names.get("fabric_template_name")
    fabric_template_smoke_name = structural_names.get("fabric_template_smoke_name")
    package_name = structural_names["package_name"]
    smoke_name = structural_names["smoke_name"]
    wiring_name = structural_names["wiring_name"]
    instance_contract_name = structural_names["instance_contract_name"]
    control_contract_name = structural_names["control_contract_name"]
    profile_clock_constraint_name = structural_names["profile_clock_constraint_name"]
    profile_contract_name = structural_names["profile_contract_name"]
    profile_resolution_name = structural_names["profile_resolution_name"]
    profile_resolution_filelist_name = structural_names["profile_resolution_filelist_name"]
    profile_synthesis_filelist_name = structural_names["profile_synthesis_filelist_name"]
    target_port_contract_name = structural_names["target_port_contract_name"]
    integration_shell_name = structural_names["integration_shell_name"]
    design_top_name = structural_names.get("design_top_name")
    extra_wrapper_names.extend(typed_chain_wrapper_names)
    extra_wrapper_names.extend(project_provider_design_names + project_provider_simulation_names)
    if has_value(fabric_template_name):
        extra_wrapper_names.append(fabric_template_name)
    extra_wrapper_names.append(control_contract_name)
    extra_wrapper_names.extend([target_port_contract_name, integration_shell_name])
    extra_wrapper_names.extend(structural_names["composition_file_names"])
    artifact_emission = artifact_emission_service.call(resolved_ir)
    software_outputs = artifact_emission["software"]
    software_output_names = sorted(software_outputs)
    for name, contents in items(software_outputs):
        compiler.PublishStage.write(os.path.join(generated_dir, name), contents)
    unified_manifests = artifact_emission["unified_manifest"]
    unified_manifest_names = sorted(unified_manifests)
    for name, contents in items(unified_manifests):
        compiler.PublishStage.write(os.path.join(generated_dir, name), contents)
    for name, contents in items(artifact_emission["report"]):
        compiler.PublishStage.write(os.path.join(generated_dir, name), contents)
    platform_outputs = artifact_emission["platform"]
    for name, contents in items(platform_outputs):
        path = os.path.join(out_dir, name)
        compiler.PublishStage.write(
            path, contents if isinstance(contents, str) else yaml_dump(contents)
        )
    if platform_outputs:
        compiler.PublishStage.write(
            os.path.join(out_dir, "platform.f"),
            "\n".join(map(stringify, grep(list(platform_outputs.keys()), re.compile("\\.sv\\Z"))))
            + "\n",
        )
    resolved_ir_name = "resolved_ir.yaml"
    resolved_ir_path = os.path.join(out_dir, resolved_ir_name)
    wrapper_filelist = [
        f"generated/{name}" for name in compact(extra_wrapper_names + [wrapper_name])
    ]
    manifest_rows = []
    manifest_rows.append(["config", "name", config_name])
    manifest_rows.append(["config", "schema", schema])
    manifest_rows.append(["config", "sha256", config_digest])
    manifest_rows.append(["generator", "source_sha256", component_digest])
    for manifest in ip_manifests:
        for source in manifest.get("sources"):
            manifest_rows.append(
                [
                    "ip_source",
                    f"{stringify(manifest.get('name'))}:{stringify(source)}",
                    sha256(os.path.join(ROOT, source)),
                ]
            )
    for manifest in ip_manifests:
        manifest_rows.append(["ip_manifest", manifest.get("name"), manifest.get("path")])
    for implementation in master_implementations:
        manifest_rows.append(
            ["master_implementation", implementation["master"], implementation["provider"]]
        )
        for mode in source_inventory_modes:
            for source in implementation["sources"][mode]:
                manifest_rows.append(
                    [
                        "master_source",
                        f"{implementation['master']}:{mode}:{stringify(source)}",
                        sha256(os.path.join(ROOT, source)),
                    ]
                )
            for define in implementation["defines"][mode]:
                manifest_rows.append(
                    ["master_define", f"{implementation['master']}:{mode}", define]
                )
    manifest_rows.append(["topology", "masters", len(masters)])
    manifest_rows.append(["topology", "targets", len(targets)])
    manifest_rows.append(["topology", "regions", len(region_data)])
    manifest_rows.append(["topology", "bridges", len(bridge_data)])
    manifest_rows.append(["topology", "paths", len(path_data)])
    manifest_rows.append(["topology", "interrupts", len(interrupt_data)])
    for path, digest in items(relative_inputs):
        manifest_rows.append(["source", path, digest])
    manifest_rows.append(["generated", "package", f"generated/{config_name}_pkg.sv"])
    manifest_rows.append(["generated", "smoke", f"generated/{config_name}_smoke.sv"])
    manifest_rows.append(["generated", "header", f"generated/{config_name}.h"])
    manifest_rows.append(["generated", "irq_header", f"generated/{stringify(irq_header_name)}"])
    manifest_rows.append(
        ["generated", "linker_fragment", f"generated/{stringify(linker_fragment_name)}"]
    )
    manifest_rows.append(
        ["generated", "linker_script", f"generated/{stringify(linker_script_name)}"]
    )
    manifest_rows.append(["generated", "device_tree", f"generated/{stringify(dts_name)}"])
    if has_value(use_cfg):
        manifest_rows.append(
            ["generated", "cfg_driver_header", f"generated/{stringify(cfg_driver_header_name)}"]
        )
    if has_value(use_cfg):
        manifest_rows.append(
            ["generated", "cfg_driver_source", f"generated/{stringify(cfg_driver_source_name)}"]
        )
    for name in [
        "socgen_platform.h",
        "socgen_irqs.h",
        "socgen_linker.ld",
        "socgen_devices.h",
        "socgen_devices.c",
        "socgen_test_registry.h",
        "socgen_test_registry.c",
        "build_contract.yaml",
        "simulation_contract.yaml",
    ]:
        if name in software_output_names:
            manifest_rows.append(["generated", "project_software_contract", f"generated/{name}"])
    for name in unified_manifest_names:
        manifest_rows.append(["generated", "unified_manifest", f"generated/{name}"])
    manifest_rows.append(["generated", "resolved_ir", resolved_ir_name])
    for path in platform_outputs.keys():
        manifest_rows.append(["generated", "platform", path])
    if platform_outputs:
        manifest_rows.append(["generated", "platform_filelist", "platform.f"])
    manifest_rows.append(["generated", "address_map", "generated/address_map.csv"])
    manifest_rows.append(
        ["generated", "performance_contract", "generated/performance_contract.csv"]
    )
    manifest_rows.append(["generated", "target_contract", "generated/target_contract.csv"])
    manifest_rows.append(["generated", "provider_capability", "generated/provider_capability.csv"])
    manifest_rows.append(["generated", "interrupt_map", "generated/interrupt_map.csv"])
    manifest_rows.append(["generated", "clock_reset_map", "generated/clock_reset_map.csv"])
    manifest_rows.append(["generated", "feature_contract", "generated/feature_contract.csv"])
    manifest_rows.append(["generated", "control_binding_map", "generated/control_binding_map.csv"])
    manifest_rows.append(
        ["generated", "integration_binding_map", "generated/integration_binding_map.csv"]
    )
    if has_value(fabric_plan_name):
        manifest_rows.append(
            ["generated", "fabric_plan", f"generated/{stringify(fabric_plan_name)}"]
        )
    if has_value(fabric_template_smoke_name):
        manifest_rows.append(
            [
                "generated",
                "fabric_template_smoke",
                f"generated/{stringify(fabric_template_smoke_name)}",
            ]
        )
    if has_value(typed_chain_smoke_name):
        manifest_rows.append(
            ["generated", "typed_chain_smoke", f"generated/{stringify(typed_chain_smoke_name)}"]
        )
    if has_value(profile_clock_constraint_name):
        manifest_rows.append(
            ["generated", "profile_clocks", f"generated/{stringify(profile_clock_constraint_name)}"]
        )
    if has_value(profile_contract_name):
        manifest_rows.append(
            ["generated", "integration_profile", f"generated/{stringify(profile_contract_name)}"]
        )
    if has_value(profile_resolution_name):
        manifest_rows.append(
            [
                "generated",
                "integration_profile_resolution",
                f"generated/{stringify(profile_resolution_name)}",
            ]
        )
    if has_value(profile_resolution_filelist_name):
        manifest_rows.append(
            [
                "generated",
                "integration_profile_resolved_filelist",
                f"generated/{stringify(profile_resolution_filelist_name)}",
            ]
        )
    manifest_rows.append(["generated", "wiring_contract", f"generated/{stringify(wiring_name)}"])
    manifest_rows.append(
        ["generated", "target_instance_contract", f"generated/{stringify(instance_contract_name)}"]
    )
    manifest_rows.append(
        ["generated", "control_binding_contract", f"generated/{stringify(control_contract_name)}"]
    )
    manifest_rows.append(
        ["generated", "target_port_contract", f"generated/{stringify(target_port_contract_name)}"]
    )
    for path in wrapper_filelist:
        manifest_rows.append(["generated", "wrapper", path])
    for implementation in master_implementations:
        for name in (
            implementation.get("configuration", None)["files"]
            if implementation.get("configuration", None) is not None
            else None
        ) or []:
            manifest_rows.append(["generated", "core_configuration", f"generated/{name}"])
    compiler.PublishStage.write(
        os.path.join(out_dir, "manifest.tsv"),
        "\n".join(map(stringify, ["\t".join(map(stringify, row)) for row in manifest_rows])) + "\n",
    )
    source_manifest = [f"{stringify(digest)}  {path}" for (path, digest) in items(relative_inputs)]
    compiler.PublishStage.write(
        os.path.join(out_dir, "source_manifest.sha256"),
        "\n".join(map(stringify, source_manifest)) + "\n",
    )
    try:
        source_closure = source_closure_planner.plan(
            root=ROOT,
            out_dir=out_dir,
            backend=backend,
            ip_manifests=ip_manifests,
            master_implementations=master_implementations,
            provider_modes=provider_modes,
            emit_analysis_synthesis=emit_analysis_synthesis,
            integration_sources=integration_sources,
            wrapper_filelist=wrapper_filelist,
            typed_chain_wrapper_names=typed_chain_wrapper_names,
            project_provider_design_names=project_provider_design_names,
            project_provider_simulation_names=project_provider_simulation_names,
            project_provider_simulation_sources=project_provider_simulation_sources,
            runtime_config_enabled=runtime_config_features.get("enabled", False) is True,
            profile_resolution_filelist=structural_names.get("profile_resolution_filelist"),
            profile_synthesis_filelist=structural_names.get("profile_synthesis_filelist"),
            names={
                "package": package_name,
                "wiring": wiring_name,
                "instance_contract": instance_contract_name,
                "control_contract": control_contract_name,
                "integration_shell": integration_shell_name,
                "smoke": smoke_name,
                "target_port_contract": target_port_contract_name,
                "fabric_template": fabric_template_name,
                "fabric_template_smoke": fabric_template_smoke_name,
                "typed_chain_smoke": typed_chain_smoke_name,
                "wrapper": wrapper_name,
                "design_top": design_top_name,
            },
        )
    except source_closure_planner.Error as error:
        fail_config(f"source-closure planning failed: {error}", code="SOCGEN-E525")
    filelist_contract = source_closure["filelists"]
    closure_metadata = source_closure["metadata"]
    verilator_fabric_filelist = closure_metadata["verilator_fabric_filelist_name"]
    vivado_resolved_filelist_name = closure_metadata["vivado_resolved_filelist_name"]
    vivado_synthesis_resolved_filelist_name = closure_metadata[
        "vivado_synthesis_resolved_filelist_name"
    ]
    resolved_document = copy.deepcopy(resolved_ir)
    resolved_document["filelists"] = filelist_contract
    resolved_ir = resolved_ir_module.build(resolved_document)
    try:
        fabric_budget = fabric_budget_module.build(resolved_ir)
    except diagnostics.Error as error:
        fail_config(stringify(error), code=error.code, context=error.context, hint=error.hint)
    fabric_budget_yaml = "fabric_budget.yaml"
    fabric_budget_markdown = "fabric_budget.md"
    compiler.PublishStage.write(
        os.path.join(generated_dir, fabric_budget_yaml), yaml_dump(fabric_budget)
    )
    compiler.PublishStage.write(
        os.path.join(generated_dir, fabric_budget_markdown),
        fabric_budget_module.render_markdown(fabric_budget),
    )
    try:

        def build_ir(ir):
            return filelist_emitter.emit(ir)

        for name, contents in items(
            compiler.EmitStage.call("filelist", resolved_ir, callback=build_ir).payload
        ):
            path = os.path.join(out_dir, name)
            compiler.PublishStage.write(path, contents)
    except filelist_emitter.Error as error:
        fail_config(f"filelist emission failed: {error}", code="SOCGEN-E520")
    compiler.PublishStage.write(resolved_ir_path, resolved_ir_module.dump(resolved_ir))
    try:
        reloaded_resolved_ir = resolved_ir_module.load(resolved_ir_path)
    except resolved_ir_module.Error as error:
        fail_config(f"resolved IR serialization failed: {error}", code="SOCGEN-E420")
    if reloaded_resolved_ir != resolved_ir:
        fail_config("resolved IR round-trip changed the document", code="SOCGEN-E420")
    if has_value(vivado_resolved_filelist_name):
        manifest_rows.append(
            ["generated", "vivado_resolved_filelist", vivado_resolved_filelist_name]
        )
    manifest_rows.append(["generated", "smoke_filelist", "smoke.f"])
    manifest_rows.append(
        ["generated", "fabric_budget", f"generated/{stringify(fabric_budget_yaml)}"]
    )
    manifest_rows.append(
        ["generated", "fabric_budget_report", f"generated/{stringify(fabric_budget_markdown)}"]
    )
    if has_value(profile_synthesis_filelist_name):
        manifest_rows.append(
            [
                "generated",
                "integration_profile_synthesis_filelist",
                f"generated/{stringify(profile_synthesis_filelist_name)}",
            ]
        )
    if has_value(vivado_synthesis_resolved_filelist_name):
        manifest_rows.append(
            [
                "generated",
                "vivado_synthesis_resolved_filelist",
                vivado_synthesis_resolved_filelist_name,
            ]
        )
    compiler.PublishStage.write(
        os.path.join(out_dir, "manifest.tsv"),
        "\n".join(map(stringify, ["\t".join(map(stringify, row)) for row in manifest_rows])) + "\n",
    )
    lock = {
        "lock_schema": 1,
        "config": config_name,
        "config_path": config_path.removeprefix(f"{ROOT}/"),
        "input_kind": input_kind,
        "config_sha256": config_digest,
        "generator_profile": active_generator_profile,
        "generator_sha256": component_digest,
        "generator_sources": {
            path: sha256(os.path.join(ROOT, path)) for path in active_generator_components
        },
        "git_commit": git_commit,
        "python": sys.version.split()[0],
        "tool_versions": {
            "verilator": verilator_version,
            "vivado_profile": os.environ.get("VIVADO_VERSION", "not_invoked"),
        },
        "environment": {
            "project_memory_limit_gib": os.environ.get("PROJECT_MEMORY_LIMIT_GIB", "512"),
            "host_memory_limit_gib": os.environ.get("HOST_MEMORY_LIMIT_GIB", "906"),
            "xelab_threads": os.environ.get("SOCGEN_XELAB_THREADS", "2"),
        },
        "sources": as_dict(relative_inputs),
        "integration_profiles": stringify_keys(integration_profiles),
        "integration_profile_resolution": resolved_integration_profiles,
        "outputs": {},
    }
    compiler.PublishStage.write(os.path.join(out_dir, "normalized.yaml"), yaml_dump(normalized))
    if has_value(options.get("resolve_profile")):
        resolve_arg = " --resolve-profile"
    else:
        resolve_arg = ""
    replay_input_path = config_path.removeprefix(f"{ROOT}/")
    if input_kind == "project_spec":
        if has_value(allocation_lock_path):
            lock_arg = ' --allocation-lock "$archive_dir/allocation_lock.yaml"'
        else:
            lock_arg = ""
        direct_replay = f'--project "$archive_dir/project.yaml"{stringify(lock_arg)}'
    else:
        direct_replay = f'--config "$repo_root/{stringify(replay_input_path)}"'
    replay = f'''#!/usr/bin/env bash
set -euo pipefail
archive_dir=$(cd "$(dirname "${{BASH_SOURCE[0]}}")" && pwd)
repo_root="$archive_dir"
while [[ "$repo_root" != / && ! -f "$repo_root/tools/socgen/socgen.py" ]]; do
  repo_root=$(dirname "$repo_root")
done
[[ -f "$repo_root/tools/socgen/socgen.py" ]] || {{ echo "SOCGEN-E424 replay archive is outside a SocGen repository" >&2; exit 1; }}
PYTHON=$(bash "$repo_root/tools/env/python.sh")
export PYTHON
replay_out=${{SOCGEN_REPLAY_OUT:-"$repo_root/build/socgen/{config_name}_replay"}}
if [[ -f "$archive_dir/project.yaml" && -f "$archive_dir/allocation_lock.yaml" && -f "$archive_dir/resolved_config.yaml" ]]; then
  "$PYTHON" "$repo_root/tools/socgen/socgen.py" verify --out "$archive_dir"
fi
exec "$PYTHON" "$repo_root/tools/socgen/socgen.py" {stringify(direct_replay)} --out "$replay_out"{stringify(resolve_arg)}
'''
    replay_path = os.path.join(out_dir, "replay.sh")
    compiler.PublishStage.write(replay_path, replay, mode=493)
    output_paths = [
        "manifest.tsv",
        "source_manifest.sha256",
        "normalized.yaml",
        resolved_ir_name,
        "smoke.f",
        "verilator.f",
        "vivado.f",
        "replay.sh",
        f"generated/{stringify(package_name)}",
        f"generated/{stringify(wiring_name)}",
        f"generated/{stringify(instance_contract_name)}",
        f"generated/{stringify(control_contract_name)}",
        f"generated/{stringify(smoke_name)}",
        *wrapper_filelist,
        *[
            f"generated/{stringify(header_name)}",
            f"generated/{stringify(irq_header_name)}",
            f"generated/{stringify(linker_fragment_name)}",
            f"generated/{stringify(linker_script_name)}",
            f"generated/{stringify(dts_name)}",
            "generated/address_map.csv",
            "generated/connectivity.csv",
            "generated/performance_contract.csv",
            "generated/target_contract.csv",
            "generated/provider_capability.csv",
            "generated/interrupt_map.csv",
            "generated/clock_reset_map.csv",
            "generated/feature_contract.csv",
            "generated/control_binding_map.csv",
            "generated/integration_binding_map.csv",
        ],
    ]
    output_paths.extend(
        [
            f"generated/{stringify(fabric_budget_yaml)}",
            f"generated/{stringify(fabric_budget_markdown)}",
        ]
    )
    output_paths.extend([f"generated/{name}" for name in software_output_names])
    output_paths.extend([f"generated/{name}" for name in unified_manifest_names])
    output_paths.extend(list(resolved_ir["filelists"].keys()))
    deduplicate(output_paths)
    if has_value(fabric_plan_name):
        output_paths.append(f"generated/{stringify(fabric_plan_name)}")
    if has_value(fabric_template_smoke_name):
        output_paths.append(f"generated/{stringify(fabric_template_smoke_name)}")
    if has_value(typed_chain_smoke_name):
        output_paths.append(f"generated/{stringify(typed_chain_smoke_name)}")
    output_paths.extend([f"generated/{name}" for name in project_provider_artifact_names])
    if has_value(profile_contract_name):
        output_paths.append(f"generated/{stringify(profile_contract_name)}")
    if has_value(profile_resolution_name):
        output_paths.append(f"generated/{stringify(profile_resolution_name)}")
    if has_value(profile_resolution_filelist_name):
        output_paths.append(f"generated/{stringify(profile_resolution_filelist_name)}")
    if has_value(profile_synthesis_filelist_name):
        output_paths.append(f"generated/{stringify(profile_synthesis_filelist_name)}")
    if has_value(profile_clock_constraint_name):
        output_paths.append(f"generated/{stringify(profile_clock_constraint_name)}")
    if has_value(vivado_resolved_filelist_name):
        output_paths.append(vivado_resolved_filelist_name)
    if has_value(vivado_synthesis_resolved_filelist_name):
        output_paths.append(vivado_synthesis_resolved_filelist_name)
    if has_value(verilator_fabric_filelist):
        output_paths.append(verilator_fabric_filelist)
    output_paths.extend(list(platform_outputs.keys()))
    if platform_outputs:
        output_paths.append("platform.f")
    lock["outputs"] = {path: sha256(os.path.join(out_dir, path)) for path in output_paths}
    compiler.PublishStage.write(os.path.join(out_dir, "lock.yaml"), yaml_dump(lock))
    print(
        f"SOCGEN_GENERATE_PASS config={config_name} out={stringify(out_dir)} hash={stringify(config_digest)}"
    )
