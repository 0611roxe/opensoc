"""Resolve project YAML against its platform, catalog and accepted resource allocations."""

import copy
import os
from collections import defaultdict

import socgen.lib.artifacts.software_dependencies as software_dependencies
import socgen.lib.catalog.capabilities as capabilities
import socgen.lib.catalog.catalog_implementation as catalog_implementation
import socgen.lib.catalog.catalog_loader as catalog_loader
import socgen.lib.catalog.core_catalog_loader as core_catalog_loader
import socgen.lib.catalog.software_provider_registry as software_provider_registry
import socgen.lib.catalog.source_bundle_loader as source_bundle_loader
import socgen.lib.compiler.config_loader as config_loader
import socgen.lib.contracts.fragment_contract as fragment_contract
import socgen.lib.project.address_allocator as address_allocator
import socgen.lib.project.core_resolution as core_resolution
import socgen.lib.project.interrupt_allocator as interrupt_allocator
import socgen.lib.project.platform_profile_loader as platform_profile_loader
import socgen.lib.project.platform_profile_validator as platform_profile_validator
import socgen.lib.project.project_model as project_model
import socgen.lib.project.project_resolution as project_resolution
import socgen.lib.project.project_schema_validator as project_schema_validator
import socgen.lib.project.system_identity as system_identity_module
from socgen.lib.project.allocation_lock import (
    ALLOCATION_SCHEMA,
    allocation_lock,
    diff,
    digest,
    empty_lock,
    load_allocation_lock,
    load_yaml,
    reject_input,
    relative,
    sha256,
)
from socgen.lib.support import (
    absolute_path,
    as_dict,
    deduplicate,
    delete,
    difference,
    dig,
    enumerate_values,
    filtered,
    flat_map_values,
    glob_paths,
    has_value,
    index_of,
    intersection,
    items,
    lookup,
    realpath,
    sorted_entries,
    split_text,
    stringify,
    subset,
    translate,
    unique,
)

SUPPORTED_BASES = {"project_base": "soc/configs/project_base.yaml"}


def resolve(*, project_path, root, previous_lock_path=None):
    try:
        root = realpath(root)
        project_real = inside_file(project_path, root, "project")
        raw_project = load_yaml(project_real, "project")
        input_project = project_schema_validator.validate(raw_project)
        canonical_project = input_project
        platform_root = os.path.join(root, "soc", "platform_profiles")
        platform_profile = platform_profile_loader.load(
            platform_root, canonical_project["platform_profile"]
        )
        project = project_model.resolver_view(canonical_project)
        base_relative = lookup(SUPPORTED_BASES, project["base_profile"])
        if not has_value(base_relative):
            reject_input(
                f"unsupported base profile {stringify(project['base_profile'])}", code="SOCGEN-E423"
            )
        base_path = os.path.join(root, base_relative)
        (base, base_sources) = config_loader.load(base_path, root=root)
        validate_boot_contract(base)
        catalog_root = os.path.join(root, "soc", "catalog")
        catalog = catalog_loader.load(catalog_root)
        entries = catalog["entries"]
        validate_memory_catalog(canonical_project, entries)
        source_bundles = source_bundle_loader.load(
            os.path.join(root, "soc", "source_bundles.yaml"), root=root
        )
        source_bundle_loader.validate_catalog(entries, source_bundles)
        software_provider_registry.validate_catalog(entries)
        core_catalog = core_catalog_loader.load(catalog_root)
        if previous_lock_path and os.path.isfile(previous_lock_path):
            previous_lock = load_allocation_lock(previous_lock_path)
        else:
            previous_lock = empty_lock()
        validate_instance_contracts(
            project,
            entries,
            source_bundles=source_bundles,
            platform_profile=platform_profile,
            declared_domains=list(canonical_project["clock_domains"].keys()),
            strict_domains=True,
        )
        enabled = filtered(project["peripherals"], lambda _name, instance: instance["enabled"])
        managed_names = list(project["peripherals"].keys())
        masters = deep_copy(base["masters"])
        for name in sorted(enabled):
            initiator = entries[enabled[name]["type"]].get("initiator")
            if not has_value(initiator):
                continue
            masters.append(
                {
                    "name": f"{name}{stringify(initiator['name_suffix'])}",
                    "protocol": initiator["protocol"],
                    "data_width": initiator["data_width"],
                    "id_width": initiator["id_width"],
                    "clock_domain": initiator["clock_domain"],
                    "security": initiator["security"],
                }
            )
        system = project["system"]
        core_contract = resolve_core_contract(canonical_project, system, core_catalog)
        if has_value(core_contract):
            core_master = next((master for master in masters if master["name"] == "core"), None)
            if not has_value(core_master):
                reject_input("selected base has no core master", code="SOCGEN-E423")
            core_master["data_width"] = system["fabric_data_width"]
            core_master["id_width"] = system["fabric_id_width"]
            core_master["clock_domain"] = (
                dig(canonical_project, "cpu", "clock_domain") or core_master["clock_domain"]
            )
        masters = assign_array_indices(masters, dig(previous_lock, "indices", "masters"))
        master_names = [stringify(master["name"]) for master in masters]
        validate_access(enabled, master_names)
        config = deep_copy(base)
        delete(config, "base_config")
        delete(config, "reference_map")
        delete(config, "bridges")
        delete(config, "paths")
        config["schema"] = 2
        config["name"] = project["name"]
        config["backend"] = "typed_fabric"
        config["path_planning"] = "capability"
        if not config.get("adapter_catalog"):
            config["adapter_catalog"] = "soc/ip/adapters/ocn_adapter_catalog.yaml"
        config["provider_modes"] = ["simulation"]
        provider_manifests = provider_manifests_for(enabled, entries, source_bundles)
        provider_manifests.extend(
            memory_provider_manifests_for(canonical_project, entries, source_bundles)
        )
        if has_value(core_contract):
            provider_manifests.extend(core_contract["manifests"])
        deduplicate(provider_manifests)
        config.get("ip_manifests").extend(provider_manifests)
        config["platform"] = None
        config["features"] = deep_copy(
            canonical_project.get("features", config.get("features", {}))
        )
        config["software"] = deep_copy(config["software"])
        config.get("software")["image_base"] = dig(canonical_project, "software", "image_base")
        config["fabric"] = deep_copy(config["fabric"])
        config.get("fabric")["data_width"] = system["fabric_data_width"]
        config.get("fabric")["address_width"] = system["address_width"]
        config.get("fabric")["local_id_width"] = system["fabric_id_width"]
        config.get("fabric")["target_id_width"] = system["fabric_id_width"] + bit_width(
            len(masters) - 1
        )
        config["clock_domains"] = {
            name: {
                "clock": domain["clock_port"],
                "reset": domain["reset_port"],
                "source": "external",
                "reset_active": domain["reset_active"],
            }
            for (name, domain) in items(canonical_project["clock_domains"])
        }
        config["masters"] = masters
        if core_contract and bool(core_contract["manifests"]):
            apply_core(config, core_contract["provider"])
        base_regions = [
            region for region in deep_copy(base["regions"]) if region["name"] not in managed_names
        ]
        base_peripherals = [
            peripheral
            for peripheral in deep_copy(base.get("peripherals", []))
            if peripheral["name"] not in managed_names
        ]
        base_interrupts = [
            interrupt
            for interrupt in deep_copy(base.get("interrupts", []))
            if not (
                interrupt.get("owner", "") in managed_names
                or interrupt.get("name", "") in managed_names
            )
        ]
        base_targets = deep_copy(base["targets"])
        (_boot_name, boot) = next(
            (
                (_name, memory)
                for (_name, memory) in items(canonical_project["memories"])
                if memory["role"] == "boot"
            ),
            None,
        )
        boot_start = dig(boot, "address", "value")
        boot_end = boot_start + boot["size"]
        boot_region = next(
            (region for region in base_regions if dig(region, "attributes", "executable")), None
        )
        if not has_value(boot_region):
            reject_input(
                "schema-2 boot memory target is absent from the project base", code="SOCGEN-E426"
            )
        boot_region["start"] = boot_start
        boot_region["end"] = boot_end
        boot_region["access"] = boot["access"]
        boot_region.get("attributes")["cacheable"] = boot["cacheable"]
        boot_target = base_targets[boot_region["target"]]
        boot_target["data_width"] = system["fabric_data_width"]
        boot_target["id_width"] = dig(config, "fabric", "target_id_width")
        boot_target["clock_domain"] = boot["clock_domain"]
        base_islands = deep_copy(base.get("islands", {}))
        address_result = allocate_addresses(
            project,
            enabled,
            entries,
            base_regions,
            previous_lock["address"],
            system["address_width"],
        )
        interrupt_result = allocate_interrupts(
            enabled, entries, base_interrupts, previous_lock["interrupt"], project
        )
        generated_regions = []
        generated_peripherals = []
        generated_interrupts = []
        target_specs = {}
        island_members = defaultdict(list)
        for name in sorted(enabled):
            instance = enabled[name]
            entry = entries[instance["type"]]
            allocation = address_result["allocations"][name]

            def build_alias(alias_entry):
                alias_allocation = address_result["allocations"][alias_entry["name"]]
                return {
                    "name": alias_entry["name"],
                    "start": alias_allocation["base"],
                    "end": alias_allocation["end"],
                    "access": alias_entry["access"],
                }

            aliases = [build_alias(alias_entry) for alias_entry in instance.get("aliases", [])]
            protocol = instance.get("protocol", dig(entry, "interface", "default_protocol"))
            clock_domain = resolved_clock_domain(instance, entry, project)
            if has_value(instance.get("island")):
                island_name = instance["island"]
                island = resolved_island(island_name, project, base_islands)
                target_specs[island_name] = island_target(island_name, island)
                target_name = island_name
                island_members[island_name].append(name)
                generated_peripherals.append(
                    {
                        "name": name,
                        "island": island_name,
                        "start": allocation["base"],
                        "end": allocation["end"],
                        "aliases": aliases,
                        "irq": 0,
                    }
                )
            else:
                target_name = name
                target_specs[name] = capabilities.direct_target(
                    entry=entry,
                    protocol=protocol,
                    clock_domain=clock_domain,
                    fabric_data_width=config["fabric"]["data_width"],
                    target_id_width=config["fabric"]["target_id_width"],
                )
            generated_regions.append(
                {
                    "name": name,
                    "target": target_name,
                    "start": allocation["base"],
                    "end": allocation["end"],
                    "access": instance["access"],
                    "attributes": region_attributes(entry, instance),
                }
            )
            for alias_entry in aliases:
                generated_regions.append(
                    {
                        "name": alias_entry["name"],
                        "target": target_name,
                        "start": alias_entry["start"],
                        "end": alias_entry["end"],
                        "access": alias_entry["access"],
                        "attributes": {**region_attributes(entry, instance), **{"alias_of": name}},
                    }
                )
            if dig(entry, "interrupts", "role") == "plic_source":
                for irq_index in range(entry["interrupts"]["count"]):
                    if irq_index == 0:
                        key = name
                    else:
                        key = f"{name}:{stringify(irq_index)}"
                    irq = interrupt_result["allocations"][key]
                    generated_interrupts.append(
                        {
                            "name": translate(key, ":", "_"),
                            "source": irq["source"],
                            "owner": name,
                            "clock_domain": clock_domain,
                            "plic_target": "machine_external",
                            "sync_chain": ["source_sync", "plic_gateway", "target_sync"],
                        }
                    )
        for name in managed_names:
            delete(base_targets, name)
        for name in project["islands"].keys():
            if not lookup(island_members, name):
                delete(base_targets, name)
        for name, spec in items(target_specs):
            base_targets[name] = spec
        config["targets"] = assign_indices(base_targets, dig(previous_lock, "indices", "targets"))
        regions = base_regions + generated_regions
        config["regions"] = assign_array_indices(regions, dig(previous_lock, "indices", "regions"))
        project_island_names = list(project["islands"].keys())
        for name in project_island_names:
            delete(base_islands, name)
        for name, names in items(island_members):
            island = resolved_island(name, project, base_islands)
            ordered_names = stable_local_order(
                name, names, dig(previous_lock, "indices", "island_peripherals", name)
            )
            windows = [
                subset(region, "start", "end")
                for region in sorted(
                    [region for region in generated_regions if region["target"] == name],
                    key=lambda region: region["start"],
                )
            ]
            base_islands[name] = {
                "protocol": island["protocol"],
                "target": name,
                "clock_domain": island["clock_domain"],
                "peripherals": ordered_names,
                "windows": windows,
            }
        config["islands"] = base_islands
        config["peripherals"] = base_peripherals + generated_peripherals
        config["interrupts"] = base_interrupts + generated_interrupts
        config["configuration_inputs"] = configuration_inputs(
            root, project_real, base_sources, catalog_root, platform_profile, source_bundles
        )
        software_contract = deep_copy(canonical_project["software"])
        software_contract["generated_headers"] = software_dependencies.generated_headers(
            canonical_project["name"]
        )
        software_inputs = software_source_inputs(root, canonical_project)
        if software_contract["profile"] == "baremetal_selftest":
            software_inputs.extend(software_provider_inputs(root, enabled, entries, selftest=True))
            software_contract["include_dirs"] = unique(
                software_contract["include_dirs"] + ["software/socgen/include"]
            )
        software_inputs = software_dependencies.collect(
            root=root,
            sources=software_inputs,
            headers=software_contract["headers"],
            include_dirs=software_contract["include_dirs"],
            generated_headers=software_contract["generated_headers"],
        )
        software_contract["headers"] = sorted_entries(
            difference(
                software_inputs, [software_contract["startup"], *software_contract["sources"]]
            )
        )
        config.get("configuration_inputs").extend(software_inputs)
        config.get("configuration_inputs").extend(provider_manifests)
        deduplicate(config.get("configuration_inputs"))
        config.get("configuration_inputs").sort()
        resolved_provider_instances = provider_instances(
            enabled, entries, source_bundles, config, address_result, generated_interrupts
        )
        resolved_system_roles = resolve_system_roles(
            enabled, entries, platform_profile=platform_profile
        )
        resolved_system_identity = system_identity_module.build(
            project=canonical_project,
            model=config,
            provider_instances=resolved_provider_instances,
            system_roles=resolved_system_roles,
        )
        identity_instance = next(
            (
                instance
                for instance in resolved_provider_instances
                if instance["name"] == resolved_system_identity["instance"]
            ),
            None,
        )
        if not has_value(identity_instance):
            reject_input(
                "resolved system_identity provider instance is missing", code="SOCGEN-E429"
            )
        identity_instance["parameters"] = {
            **identity_instance["parameters"],
            **system_identity_module.parameters(resolved_system_identity),
        }
        candidate_lock = allocation_lock(
            root=root,
            project_path=project_real,
            project=canonical_project,
            catalog=catalog,
            platform_profile=platform_profile,
            source_bundles=source_bundles,
            base_sources=base_sources,
            address_result=address_result,
            interrupt_result=interrupt_result,
            config=config,
            provider_instances=resolved_provider_instances,
            master_instance=core_contract,
            system_roles=resolved_system_roles,
            system_identity=resolved_system_identity,
        )
        config["project_resolution"] = {
            "schema": 1,
            "project": relative(root, project_real),
            "project_schema": canonical_project["schema"],
            "input_project_schema": input_project["schema"],
            "base_profile": project["base_profile"],
            "platform_profile": platform_profile["name"],
            "platform_profile_schema": platform_profile["schema"],
            "platform_profile_version": platform_profile["version"],
            "platform_profile_sha256": sha256(platform_profile["source"]),
            "source_bundle_schema": source_bundles["schema"],
            "source_bundle_sha256": sha256(source_bundles["source"]),
            "address_policy": system["address_policy"],
            "allocation_schema": ALLOCATION_SCHEMA,
            "catalog_schema": catalog["schema"],
            "catalog_version": catalog["catalog_version"],
            "fragment_abi": fragment_contract.ABI,
            "allocation_sha256": digest(candidate_lock),
            "provider_profile": system["provider_profile"],
            "provider_backend": system["provider_backend"],
            "provider_composition": capabilities.provider_composition(enabled, entries),
            "master_instance": core_contract and deep_copy(core_contract),
            "implementation_status": "catalog_structural_provider"
            if not provider_manifests
            else "catalog_real_provider_bound",
            "instances": resolved_provider_instances,
            "system_roles": resolved_system_roles,
            "system_identity": deep_copy(resolved_system_identity),
            "reset_policy": {
                "kind": "static_global",
                "assertion": "asynchronous",
                "domain_release": "synchronous",
                "cpu_release_after_fabric_cycles": 4,
                "cpu_clock_domain": dig(canonical_project, "cpu", "clock_domain"),
                "domains": sorted(canonical_project["clock_domains"].keys()),
            },
            "sideband_links": provider_sideband_links(enabled, entries),
        }
        config.get("project_resolution").update(
            {
                "cpu": deep_copy(canonical_project["cpu"]),
                "clock_domains": deep_copy(canonical_project["clock_domains"]),
                "memories": deep_copy(canonical_project["memories"]),
                "software_contract": software_contract,
                "simulation_contract": deep_copy(canonical_project["simulation"]),
            }
        )
        compiler_config = deep_copy(config)
        compiler_config["schema"] = 1
        return project_resolution.build(
            {
                "resolution_schema": project_resolution.SCHEMA,
                "project": canonical_project,
                "canonical_project_source": deep_copy(raw_project),
                "input_project": input_project,
                "model": config,
                "config": compiler_config,
                "allocation_lock": candidate_lock,
                "previous_lock": previous_lock,
                "diff": diff(previous_lock, candidate_lock),
                "sources": config["configuration_inputs"],
            }
        )
    except KeyError as exception:
        return reject_input(
            f"project resolution input is missing {stringify(exception.args[0])}",
            code="SOCGEN-E423",
        )


def resolve_core_contract(canonical_project, system, catalog):
    return core_resolution.resolve(project=canonical_project, system=system, catalog=catalog)


def validate_boot_contract(base):
    executable = [region for region in base["regions"] if dig(region, "attributes", "executable")]
    if len(executable) != 1:
        return reject_input(
            "schema-2 base profile must provide exactly one executable boot-memory target template",
            code="SOCGEN-E426",
        )


def validate_memory_catalog(project, entries):
    for name, memory in items(project["memories"]):
        entry = lookup(entries, memory["type"])
        if not has_value(entry):
            reject_input(
                f"memory {name} references unknown Catalog type {stringify(memory.get('type'))}",
                code="SOCGEN-E422",
            )
        if not (entry["kind"] == "memory" and dig(entry, "region", "kind") == "memory"):
            reject_input(
                f"memory {name} Catalog type {stringify(memory.get('type'))} is not a memory",
                code="SOCGEN-E422",
            )
        if "axi4" not in dig(entry, "interface", "protocols"):
            reject_input(
                f"memory {name} Catalog type {stringify(memory.get('type'))} does not provide AXI4",
                code="SOCGEN-E422",
            )
        if memory["role"] == "boot" and (not has_value(dig(entry, "region", "executable"))):
            reject_input(
                f"boot memory {name} Catalog type {stringify(memory.get('type'))} is not executable",
                code="SOCGEN-E422",
            )
        catalog_implementation.select(entry, memory["provider_variant"])
    return project["memories"]


def software_source_inputs(root, project):
    software = project["software"]

    def build_source(source):
        inside_file(os.path.join(root, source), root, f"software source {stringify(source)}")
        return source

    return [build_source(source) for source in [software["startup"], *software["sources"]]]


def provider_manifests_for(enabled, entries, source_bundles):

    def make_provider_manifests_for(name):
        instance = enabled[name]
        entry = entries[instance["type"]]
        return selected_implementation(instance, entry, source_bundles)["manifest"]

    return unique(
        [
            entry
            for entry in (make_provider_manifests_for(name) for name in sorted(enabled))
            if entry is not None and entry is not False
        ]
    )


def memory_provider_manifests_for(project, entries, source_bundles):

    def make_memory_provider_manifests_for(name):
        memory = project["memories"][name]
        entry = lookup(entries, memory["type"])
        if not has_value(entry):
            reject_input(
                f"memory {name} references unknown Catalog type {stringify(memory.get('type'))}",
                code="SOCGEN-E422",
            )
        return selected_implementation(memory, entry, source_bundles)["manifest"]

    return unique(
        [
            entry
            for entry in (
                make_memory_provider_manifests_for(name)
                for name in sorted(project["memories"].keys())
            )
            if entry is not None and entry is not False
        ]
    )


def region_attributes(entry, instance):
    attributes = capabilities.region_attributes(entry)
    if not (entry["kind"] == "memory" and "cacheable" in instance):
        return attributes
    return {**attributes, **{"cacheable": instance["cacheable"]}}


def selected_implementation(instance, entry, source_bundles=None):
    requested = instance.get("provider_variant")
    contract = catalog_implementation.contract(entry)
    if requested and requested not in contract["variants"]:
        reject_input(
            f"peripheral {stringify(instance.get('type'))} has unknown provider_variant {stringify(requested)}",
            code="SOCGEN-E422",
        )
    selected = catalog_implementation.select(entry, requested)
    source_bundle = selected["source_bundle"]
    manifest = source_bundles and source_bundle_loader.manifest(source_bundles, source_bundle)
    return {
        "name": selected["name"],
        "provider": dig(selected, "providers", "rtl"),
        "providers": deep_copy(selected["providers"]),
        "manifest": manifest,
        "source_bundle": source_bundle,
        "adapter_contract": deep_copy(contract["adapter_contract"]),
        "software_adapter": contract["software_adapter"],
    }


def provider_sideband_links(enabled, entries):

    def build_link(source_name):
        source = enabled[source_name]
        entry = entries[source["type"]]
        overrides = source.get("connections", {})

        def build_connection(connection):
            explicit_peer = lookup(overrides, connection["from"])
            if has_value(explicit_peer):
                peers = [split_text(explicit_peer, ".", 2)[0]]
            else:
                peers = sorted(
                    filtered(
                        enabled,
                        lambda _name, instance: instance["type"] == connection["to_type"],
                    ).keys()
                )
            if not peers:
                return None
            if len(peers) != 1:
                reject_input(
                    f"sideband {stringify(source_name)}.{stringify(connection.get('from'))} has ambiguous peer type {stringify(connection.get('to_type'))}",
                    code="SOCGEN-E422",
                )
            destination = explicit_peer or f"{stringify(peers[0])}.{stringify(connection['to'])}"
            return {
                "kind": connection["kind"],
                "from": f"{stringify(source_name)}.{stringify(connection['from'])}",
                "to": destination,
                "cdc": "auto",
            }

        return [
            entry
            for entry in (
                build_connection(connection)
                for connection in dig(
                    catalog_implementation.contract(entry),
                    "adapter_contract",
                    "default_connections",
                )
            )
            if entry is not None and entry is not False
        ]

    links = flat_map_values(build_link(source_name) for source_name in sorted(enabled))
    if len(unique(links)) != len(links):
        reject_input("resolved sideband links contain duplicates", code="SOCGEN-E422")
    return links


def allocate_addresses(project, enabled, entries, base_regions, old_lock, address_width):
    pools = project["address_pools"]
    if not pools:
        reject_input("project.address_pools must not be empty", code="SOCGEN-E423")

    def build_request(name, instance):
        entry = entries[instance["type"]]
        if has_value(instance.get("island")):
            pool = dig(project, "islands", instance.get("island"), "address_pool")
        else:
            pool = dig(entry, "address", "pool")
        primary = {
            "name": name,
            "type": instance["type"],
            "island": instance.get("island", ""),
            "pool": pool,
            "size": instance.get("size", dig(entry, "address", "default_size")),
            "min_size": dig(entry, "address", "alignment"),
            "alignment": dig(entry, "address", "alignment"),
            "address": instance["address"],
        }
        aliases = [
            {
                **primary,
                **{
                    "name": alias_entry["name"],
                    "address": alias_entry["address"],
                    "type": f"{instance['type']}_alias",
                },
            }
            for alias_entry in instance.get("aliases", [])
        ]
        return [primary, *aliases]

    requests = flat_map_values(build_request(name, instance) for (name, instance) in items(enabled))
    reserved = [
        {
            "name": f"base:{region['name']}",
            "base": region["start"],
            "size": difference(region["end"], region["start"]),
        }
        for region in base_regions
    ]

    def build_pool_name(pool_name, pool):
        for range, index in enumerate_values(pool.get("reserved", [])):
            reserved.append(
                {
                    "name": f"pool:{stringify(pool_name)}:reserved:{index}",
                    "base": range["start"],
                    "size": difference(range["end"], range["start"]),
                }
            )
        return pool.get("reserved", [])

    flat_map_values(
        build_pool_name(pool_name, pool)
        for (pool_name, pool) in sorted_entries(project["address_pools"])
    )
    return address_allocator.allocate(
        pools=pools,
        requests=requests,
        address_width=address_width,
        previous_lock=old_lock,
        reserved=reserved,
    )


def allocate_interrupts(enabled, entries, base_interrupts, old_lock, project):

    def build_request_2(name, instance):
        entry = entries[instance["type"]]
        if dig(entry, "interrupts", "role") != "plic_source":
            return []
        count = dig(entry, "interrupts", "count")
        irq = instance["irq"]
        if irq["mode"] == "none":
            reject_input(f"peripheral {name} requires an IRQ", code="SOCGEN-E421")

        def build_index(index):
            request = {"name": name, "type": instance["type"], "irq_index": index}
            if index == 0:
                request["irq"] = irq
            else:
                request["irq"] = "auto"
            return request

        return [build_index(index) for index in range(count)]

    requests = flat_map_values(
        build_request_2(name, instance) for (name, instance) in items(enabled)
    )

    def build_base_reserved(interrupt):
        key = f"base:{interrupt['name']}"
        return [
            key,
            {
                "source": interrupt["source"],
                "name": key,
                "irq_index": 0,
                "type": "base",
                "mode": "locked_auto",
            },
        ]

    base_reserved = dict(build_base_reserved(interrupt) for interrupt in base_interrupts)
    combined_old = deep_copy(old_lock)
    combined_old["interrupts"] = {**base_reserved, **combined_old.get("interrupts", {})}
    max_source = plic_source_limit(enabled, entries)
    return interrupt_allocator.allocate(
        requests=requests, max_source=max_source, previous_lock=combined_old
    )


def validate_instance_contracts(
    project, entries, *, source_bundles, platform_profile, declared_domains, strict_domains
):
    counts = defaultdict(lambda: 0)
    enabled_entries = []
    claimed_names = copy.copy(list(project["peripherals"].keys()))
    for name, instance in items(project["peripherals"]):
        type_ = instance["type"]
        entry = lookup(entries, type_)
        if not has_value(entry):
            reject_input(
                f"peripheral {name} has unknown Catalog type {stringify(type_)}", code="SOCGEN-E422"
            )
        if has_value(instance["enabled"]):
            counts[type_] += 1
        if has_value(instance["enabled"]):
            enabled_entries.append([name, entry])
        protocol = instance.get("protocol", dig(entry, "interface", "default_protocol"))
        if protocol not in dig(entry, "interface", "protocols"):
            reject_input(
                f"peripheral {name} protocol {protocol} is not supported by {stringify(type_)}",
                code="SOCGEN-E422",
            )
        irq_role = dig(entry, "interrupts", "role")
        irq_mode = dig(instance, "irq", "mode")
        if irq_role == "plic_source":
            if irq_mode == "none" and (not has_value(dig(entry, "interrupts", "optional"))):
                reject_input(f"peripheral {name} requires a PLIC source", code="SOCGEN-E421")
        elif irq_mode != "none":
            reject_input(
                f"peripheral {name} interrupt role {stringify(irq_role)} cannot allocate a PLIC source",
                code="SOCGEN-E421",
            )
        if instance.get("island") and protocol not in ["apb3", "apb4"]:
            reject_input(
                f"peripheral {name} uses an island but protocol {protocol} is not APB",
                code="SOCGEN-E425",
            )
        if not has_value(instance.get("island")) and protocol in ["apb3", "apb4"]:
            reject_input(
                f"peripheral {name} protocol {protocol} requires an island", code="SOCGEN-E425"
            )
        aliases = instance.get("aliases", [])
        if aliases:
            address = entry["address"]
            if not (address["aliases"] and address["discrete_windows"]):
                reject_input(
                    f"peripheral {name} type {stringify(type_)} does not support discrete alias windows",
                    code="SOCGEN-E425",
                )
        for alias_entry in aliases:
            alias_name = alias_entry["name"]
            if alias_name in claimed_names:
                reject_input(
                    f"alias {stringify(alias_name)} conflicts with another peripheral or alias",
                    code="SOCGEN-E425",
                )
            claimed_names.append(alias_name)
        validate_parameters(name, instance["parameters"], entry["parameters"])
        selected_implementation(instance, entry, source_bundles)
        validate_role_overrides(name, instance, entry, declared_domains, strict_domains, project)
        validate_connection_overrides(name, instance, entry, project["peripherals"], entries)
    for type_, entry in items(entries):
        count = lookup(counts, type_)
        contract = entry["instances"]
        if count < contract["min"]:
            reject_input(
                f"Catalog type {stringify(type_)} requires at least {stringify(contract.get('min'))} instances",
                code="SOCGEN-E422",
            )
        if count > contract["max"]:
            reject_input(
                f"Catalog type {stringify(type_)} supports at most {stringify(contract.get('max'))} instances",
                code="SOCGEN-E422",
            )
    enabled_types = list(filtered(counts, lambda _type, count: count > 0).keys())
    for name, entry in items(enabled_entries):
        missing = difference(entry["dependencies"], enabled_types)
        if missing:
            reject_input(
                f"peripheral {name} is missing Catalog dependencies: {stringify(','.join(map(stringify, missing)))}",
                code="SOCGEN-E422",
            )
        conflicts = intersection(entry["conflicts"], enabled_types)
        if conflicts:
            reject_input(
                f"peripheral {name} conflicts with enabled Catalog types: {stringify(','.join(map(stringify, conflicts)))}",
                code="SOCGEN-E422",
            )
    has_plic = any(
        "interrupt_controller" in entry["system_roles"] for (_name, entry) in items(enabled_entries)
    )
    plic_sources = filtered(
        enabled_entries, lambda _name, entry: dig(entry, "interrupts", "role") == "plic_source"
    )
    if bool(plic_sources) and (not has_value(has_plic)):
        reject_input(
            f"PLIC source peripherals require an enabled plic: {stringify(','.join(map(stringify, sorted([lookup(element, 0) for element in plic_sources]))))}",
            code="SOCGEN-E421",
        )
    validate_cdc_policies(project, enabled_entries)
    if dig(project, "system", "provider_backend") == "instance_adapters":
        return validate_platform_requirements(
            project, enabled_entries, platform_profile=platform_profile
        )


def validate_cdc_policies(project, enabled_entries):
    entries = as_dict(enabled_entries)
    fabric_domain = "fabric"
    for name, instance in items(project["peripherals"]):
        if not has_value(instance["enabled"]):
            continue
        entry = entries[name]
        domain = resolved_clock_domain(instance, entry, project)
        island = instance.get("island") and project["islands"][instance["island"]]
        if has_value(island):
            policy = island["cdc"]
        else:
            policy = dig(project, "system", "default_cdc_policy")
        capability = dig(entry, "clocking", "target_local_cdc")
        if domain != fabric_domain and policy == "direct":
            reject_input(
                f"peripheral {name} crosses {stringify(fabric_domain)}->{domain} but CDC policy is direct",
                code="SOCGEN-E427",
            )
        if domain != fabric_domain and capability == "unsupported":
            reject_input(
                f"peripheral {name} crosses {stringify(fabric_domain)}->{domain} but its Catalog entry forbids target-local CDC",
                code="SOCGEN-E427",
            )
        if capability == "required" and policy == "direct":
            reject_input(
                f"peripheral {name} requires target-local CDC but CDC policy is direct",
                code="SOCGEN-E427",
            )
    return project["peripherals"]


def validate_role_overrides(name, instance, entry, declared_domains, strict_domains, project):
    instance_domain = resolved_clock_domain(instance, entry, project)
    for kind in ["clock", "reset"]:
        overrides = instance.get(f"{stringify(kind)}_bindings", {})
        roles = dig(
            catalog_implementation.contract(entry), "adapter_contract", f"{stringify(kind)}_roles"
        )
        unknown = difference(list(overrides.keys()), roles)
        if unknown:
            reject_input(
                f"peripheral {name} has unknown {stringify(kind)} roles: {stringify(','.join(map(stringify, unknown)))}",
                code="SOCGEN-E427",
            )
        if not has_value(strict_domains):
            continue
        effective = provider_role_bindings(instance, entry, kind, instance_domain)
        missing = difference(list(effective.values()), declared_domains)
        if missing:
            reject_input(
                f"peripheral {name} {stringify(kind)} bindings reference undeclared domains: {stringify(','.join(map(stringify, missing)))}",
                code="SOCGEN-E427",
            )
    if not (instance.get("island") and dig(instance, "clock_bindings", "bus")):
        return None
    island_domain = dig(project, "islands", instance["island"], "clock_domain")
    if dig(instance, "clock_bindings", "bus") != island_domain:
        return reject_input(
            f"peripheral {name} bus clock override must match its island domain {stringify(island_domain)}",
            code="SOCGEN-E427",
        )


def validate_connection_overrides(name, instance, entry, all_instances, entries):
    overrides = instance.get("connections", {})
    defaults = {
        connection["from"]: connection
        for connection in dig(
            catalog_implementation.contract(entry), "adapter_contract", "default_connections"
        )
    }
    unknown = difference(list(overrides.keys()), list(defaults.keys()))
    if unknown:
        reject_input(
            f"peripheral {name} has unknown connection endpoints: {stringify(','.join(map(stringify, unknown)))}",
            code="SOCGEN-E422",
        )
    for endpoint, reference in items(overrides):
        (peer_name, peer_endpoint) = split_text(reference, ".", 2)
        peer = lookup(all_instances, peer_name)
        if not (peer and peer["enabled"]):
            reject_input(
                f"peripheral {name}.{stringify(endpoint)} references missing or disabled peer {stringify(peer_name)}",
                code="SOCGEN-E422",
            )
        contract = defaults[endpoint]
        if peer["type"] != contract["to_type"]:
            reject_input(
                f"peripheral {name}.{stringify(endpoint)} requires peer type {stringify(contract.get('to_type'))}",
                code="SOCGEN-E422",
            )
        if peer_endpoint != contract["to"]:
            reject_input(
                f"peripheral {name}.{stringify(endpoint)} requires peer endpoint {stringify(contract.get('to'))}",
                code="SOCGEN-E422",
            )
        if peer["type"] not in entries:
            reject_input(
                f"peripheral {name}.{stringify(endpoint)} references unknown Catalog peer type",
                code="SOCGEN-E422",
            )
    return overrides


def validate_platform_requirements(project, enabled_entries, *, platform_profile):
    return platform_profile_validator.validate(
        project=project, enabled_entries=enabled_entries, profile=platform_profile
    )


def validate_parameters(name, supplied, contracts):
    unknown = difference(list(supplied.keys()), list(contracts.keys()))
    if unknown:
        reject_input(
            f"peripheral {name} has unknown parameters: {stringify(','.join(map(stringify, unknown)))}",
            code="SOCGEN-E422",
        )
    for parameter, value in items(supplied):
        contract = contracts[parameter]
        if not has_value(contract["user_visible"]):
            reject_input(
                f"peripheral {name}.{stringify(parameter)} is not user configurable",
                code="SOCGEN-E422",
            )
        if contract["type"] == "bool":
            if not isinstance(value, bool):
                reject_input(
                    f"peripheral {name}.{stringify(parameter)} must be boolean", code="SOCGEN-E422"
                )
        elif contract["type"] == "integer":
            if not (type(value) is int and contract["min"] <= value <= contract["max"]):
                reject_input(
                    f"peripheral {name}.{stringify(parameter)} is out of range", code="SOCGEN-E422"
                )
        elif contract["type"] == "enum":
            if value not in contract["values"]:
                reject_input(
                    f"peripheral {name}.{stringify(parameter)} is unsupported", code="SOCGEN-E422"
                )
    return supplied


def validate_access(enabled, masters):
    for name, instance in items(enabled):
        unknown = difference(instance["access"], masters)
        if unknown:
            reject_input(
                f"peripheral {name} ACL references unknown masters: {stringify(','.join(map(stringify, unknown)))}",
                code="SOCGEN-E423",
            )
        for alias_entry in instance.get("aliases", []):
            alias_unknown = difference(alias_entry["access"], masters)
            if alias_unknown:
                reject_input(
                    f"alias {alias_entry['name']} ACL references unknown masters: {stringify(','.join(map(stringify, alias_unknown)))}",
                    code="SOCGEN-E423",
                )
    return enabled


def provider_instances(enabled, entries, source_bundles, config, address_result, interrupts):
    peripherals = {entry["name"]: entry for entry in config["peripherals"]}

    def make_provider_instance(name):
        instance = enabled[name]
        entry = entries[instance["type"]]
        implementation = selected_implementation(instance, entry, source_bundles)
        implementation_contract = catalog_implementation.contract(entry)
        island = instance.get("island")
        target = island or name
        if has_value(island):
            slot = index_of(dig(config, "islands", island, "peripherals"), name)
        else:
            slot = None
        clock_domain = resolved_clock_domain(instance, entry, {"islands": config["islands"]})
        parameters = {
            parameter: instance["parameters"].get(parameter, contract["default"])
            for (parameter, contract) in items(entry["parameters"])
        }
        result = {
            "name": name,
            "type": instance["type"],
            "provider": implementation["provider"],
            "provider_variant": implementation["name"],
            "target": target,
            "protocol": instance.get("protocol", dig(entry, "interface", "default_protocol")),
            "clock_domain": clock_domain,
            "base": dig(address_result, "allocations", name, "base"),
            "size": dig(address_result, "allocations", name, "size"),
            "parameters": parameters,
            "binding": deep_copy(implementation["adapter_contract"]),
            "providers": {
                **deep_copy(implementation["providers"]),
                **{"software": implementation_contract["software_adapter"]},
            },
            "software_binding": software_provider_registry.fetch(
                implementation_contract["software_adapter"]
            ),
            "software_adapter": implementation_contract["software_adapter"],
            "source_bundle": implementation["source_bundle"],
            "provider_manifests": {"rtl": implementation["manifest"]}
            if has_value(implementation.get("manifest"))
            else {},
            "clock_bindings": provider_clock_bindings(instance, entry, clock_domain),
            "reset_bindings": provider_reset_bindings(instance, entry, clock_domain),
            "connections": deep_copy(instance.get("connections", {})),
            "irq_sources": [
                irq["source"] for irq in [irq for irq in interrupts if irq["owner"] == name]
            ],
        }
        if has_value(island):
            result["island"] = island
        if has_value(slot):
            result["local_index"] = slot
        if name in peripherals and bool(peripherals[name].get("aliases", [])):
            result["aliases"] = deep_copy(peripherals[name]["aliases"])
        return result

    return [make_provider_instance(name) for name in sorted(enabled)]


def software_provider_inputs(root, enabled, entries, *, selftest):

    def build_path(instance):
        provider = catalog_implementation.contract(entries[instance["type"]])["software_adapter"]
        return software_provider_registry.fetch(provider)

    paths = flat_map_values(
        binding["sources"] + binding["headers"]
        for binding in [build_path(instance) for instance in list(enabled.values())]
    )
    if has_value(selftest):
        paths.extend(software_provider_registry.SELFTEST_SUPPORT_SOURCES)
    for path in sorted(unique(paths)):
        inside_file(os.path.join(root, path), root, f"software provider input {path}")
    return sorted(unique(paths))


def provider_clock_bindings(instance, entry, clock_domain):
    return provider_role_bindings(instance, entry, "clock", clock_domain)


def provider_reset_bindings(instance, entry, clock_domain):
    return provider_role_bindings(instance, entry, "reset", clock_domain)


def provider_role_bindings(instance, entry, kind, instance_domain):
    adapter_contract = catalog_implementation.contract(entry)["adapter_contract"]
    roles = adapter_contract[f"{stringify(kind)}_roles"]
    defaults = adapter_contract[f"{stringify(kind)}_defaults"]

    def build_role(role):
        default = defaults[role]
        return [role, instance_domain if default == "instance" else default]

    return {
        **dict(build_role(role) for role in roles),
        **instance.get(f"{stringify(kind)}_bindings", {}),
    }


def island_target(island_name, island):
    protocol = island["protocol"]
    return {
        "protocol": protocol,
        "data_width": 32,
        "id_width": 0,
        "clock_domain": island["clock_domain"],
        "provider_class": "typed_apb3_registers" if protocol == "apb3" else "typed_apb4_registers",
        "cdc": island["cdc"] == "target_local",
    }


def resolved_clock_domain(instance, entry, project):
    if has_value(dig(instance, "clock_bindings", "bus")):
        return dig(instance, "clock_bindings", "bus")
    if "clock_domain" in instance:
        return instance["clock_domain"]
    if has_value(instance.get("island")):
        return dig(project, "islands", instance["island"], "clock_domain")
    return lookup(dig(entry, "clocking", "allowed_domains"), 0)


def resolved_island(name, project, base_islands):
    if name in project["islands"]:
        return project["islands"][name]
    base = lookup(base_islands, name)
    if not has_value(base):
        reject_input(f"peripheral references undefined island {name}", code="SOCGEN-E425")
    return {
        "protocol": base["protocol"],
        "clock_domain": base["clock_domain"],
        "address_pool": "peripheral",
        "cdc": "auto",
    }


def resolve_system_roles(enabled, entries, *, platform_profile):
    enabled_entries = [[name, entries[enabled[name]["type"]]] for name in sorted(enabled)]
    roles = platform_profile_validator.role_instances(enabled_entries)
    return platform_profile_validator.resolve_roles(roles, platform_profile)


def plic_source_limit(enabled, entries):
    controller_name = next(
        (
            name
            for name in sorted(enabled)
            if "interrupt_controller" in entries[enabled[name]["type"]]["system_roles"]
        ),
        None,
    )
    if has_value(controller_name):
        return enabled[controller_name]["parameters"].get("source_count", 511)
    return 511


def assign_indices(entries, previous):

    def build_existing(_name, entry):
        return entry["index"]

    existing = [
        lookup(element, 0)
        for element in sorted_entries(
            items(filtered(entries, lambda _name, entry: "index" in entry)),
            key=lambda pair: build_existing(*pair),
        )
    ]
    order = stable_order(list(entries.keys()), previous, existing)
    return {
        name: {**deep_copy(entries[name]), **{"index": index}}
        for (name, index) in enumerate_values(order)
    }


def assign_array_indices(entries, previous):
    by_name = {entry["name"]: entry for entry in entries}
    existing = [
        entry["name"]
        for entry in sorted(
            [entry for entry in entries if "index" in entry], key=lambda entry: entry["index"]
        )
    ]
    return [
        {**deep_copy(by_name[name]), **{"index": index}}
        for (name, index) in enumerate_values(
            stable_order(list(by_name.keys()), previous, existing)
        )
    ]


def stable_local_order(_island, names, previous):
    return stable_order(names, previous)


def stable_order(names, previous, preferred=None):
    if preferred is None:
        preferred = []
    if isinstance(previous, dict):

        def build_prior(_name, index):
            return index

        prior = [
            lookup(element, 0)
            for element in sorted_entries(items(previous), key=lambda pair: build_prior(*pair))
        ]
    else:
        prior = []
    seed = prior + preferred
    return unique(
        [name for name in seed if name in names] + sorted_entries(difference(names, seed))
    )


def configuration_inputs(
    root, project_path, base_sources, catalog_root, platform_profile, source_bundles
):
    paths = [
        project_path,
        os.path.join(root, "soc", "project_schema.yaml"),
        platform_profile["source"],
        platform_profile["schema_source"],
        source_bundles["source"],
        *base_sources,
        *glob_paths(os.path.join(catalog_root, "**", "*.yaml")),
    ]
    return [relative(root, path) for path in sorted(unique(paths))]


def apply_core(config, core):
    master = next((entry for entry in config["masters"] if entry["name"] == "core"), None)
    if not has_value(master):
        reject_input("selected base has no core master", code="SOCGEN-E423")
    master["implementation"] = core
    return master["implementation"]


def bit_width(value):
    if value == 0:
        return 0
    return value.bit_length()


def inside_file(path, root, label):
    expanded = absolute_path(path)
    if not os.path.isfile(expanded):
        reject_input(f"{label} does not exist: {stringify(expanded)}", code="SOCGEN-E423")
    real = realpath(expanded)
    if not (real == root or real.startswith(f"{root}{stringify(os.sep)}")):
        reject_input(f"{label} escapes repository", code="SOCGEN-E423")
    return real


def deep_copy(value):
    return copy.deepcopy(value)
