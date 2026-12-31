"""Validate bus endpoints and resolve target providers, master modes and clock domains."""

import socgen.lib.catalog.provider_resolver as provider_resolver
import socgen.lib.planning.capability_planner as capability_planner
import socgen.lib.project.resource_allocator as resource_allocator
from socgen.lib.compiler.config_values import (
    Fabric,
    array_value,
    fail_config,
    integer,
    map_value,
    name_value,
)
from socgen.lib.compiler.schema_validator import FABRIC_BACKENDS
from socgen.lib.support import (
    difference,
    enumerate_values,
    has_value,
    items,
    lookup,
    stringify,
    unique,
)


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

                def match_provider_binding(manifest):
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
                    for entry in (match_provider_binding(manifest) for manifest in ip_manifests)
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

                def match_provider_class(manifest):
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
                    for entry in (match_provider_class(manifest) for manifest in ip_manifests)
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
    fabric: Fabric,
    backend,
    config,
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
    known_domains = set(clock_domains)
    if backend in FABRIC_BACKENDS and fabric.clock_domain not in known_domains:
        fail_config(f"fabric refers to unknown clock_domain {fabric.clock_domain}")
    for entry in masters + list(targets.values()):
        domain = stringify(entry.get("clock_domain"))
        if domain not in known_domains:
            fail_config(f"unknown clock_domain {domain}")
    provider_modes = provider_resolver.modes(config)
    master_implementations = provider_resolver.resolve_master_implementations(
        masters=masters,
        manifests=ip_manifests,
        modes=provider_modes,
        address_width=fabric.address_width,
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
        provider_modes,
        master_implementations,
    )
