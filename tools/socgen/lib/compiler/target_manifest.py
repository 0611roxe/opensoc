"""Validate target bindings, provider capabilities and module declarations."""

import os
import re
from pathlib import Path

from socgen.lib.compiler.config_values import (
    array_value,
    fail_config,
    integer,
    map_value,
    name_value,
)
from socgen.lib.support import (
    compact,
    enumerate_values,
    group_by,
    has_value,
    items,
    match_pattern,
    stringify,
    unique,
)


def binding_capabilities(binding, label):
    if "capabilities" not in binding:
        return None
    value = map_value(binding.get("capabilities"), f"{label}.capabilities")

    def build_id_width(width):
        parsed = integer(width, f"{label}.capabilities.id_widths")
        if parsed < 0:
            fail_config(f"{label}.capabilities.id_widths must be non-negative")
        return parsed

    id_widths = [
        build_id_width(width)
        for width in array_value(value.get("id_widths"), f"{label}.capabilities.id_widths")
    ]
    if not id_widths:
        fail_config(f"{label}.capabilities.id_widths is empty")
    if len(unique(id_widths)) != len(id_widths):
        fail_config(f"{label}.capabilities.id_widths has duplicates")
    burst_types = [
        stringify(element)
        for element in array_value(value.get("burst_types"), f"{label}.capabilities.burst_types")
    ]
    legal_bursts = [
        "single",
        "fixed",
        "incr",
        "wrap",
        "wrap4",
        "incr4",
        "wrap8",
        "incr8",
        "wrap16",
        "incr16",
    ]
    if not burst_types or any(burst not in legal_bursts for burst in burst_types):
        fail_config(f"{label}.capabilities.burst_types is empty or invalid")
    max_burst_length = integer(
        value.get("max_burst_length"), f"{label}.capabilities.max_burst_length"
    )
    max_outstanding = integer(value.get("max_outstanding"), f"{label}.capabilities.max_outstanding")
    if not 1 <= max_burst_length <= 256:
        fail_config(f"{label}.capabilities.max_burst_length must be 1..256")
    if not max_outstanding > 0:
        fail_config(f"{label}.capabilities.max_outstanding must be positive")
    ordering = stringify(value.get("ordering"))
    if ordering not in ["in_order", "per_id"]:
        fail_config(f"{label}.capabilities.ordering is invalid")
    posted_write = value.get("posted_write")
    if not isinstance(posted_write, bool):
        fail_config(f"{label}.capabilities.posted_write must be boolean")
    response = stringify(value.get("response"))
    if response not in ["axi_resp", "ahb_two_cycle_error", "pslverr"]:
        fail_config(f"{label}.capabilities.response is invalid")
    reset_owner = name_value(value.get("reset_owner"), f"{label}.capabilities.reset_owner")
    isolation = value.get("isolation")
    if not isinstance(isolation, bool):
        fail_config(f"{label}.capabilities.isolation must be boolean")
    modes = [
        stringify(element)
        for element in array_value(value.get("modes"), f"{label}.capabilities.modes")
    ]
    if not modes or any(mode not in ["synthesis", "simulation"] for mode in modes):
        fail_config(f"{label}.capabilities.modes is empty or invalid")
    if len(unique(modes)) != len(modes):
        fail_config(f"{label}.capabilities.modes has duplicates")
    return {
        "id_widths": id_widths,
        "burst_types": burst_types,
        "max_burst_length": max_burst_length,
        "max_outstanding": max_outstanding,
        "ordering": ordering,
        "posted_write": posted_write,
        "response": response,
        "reset_owner": reset_owner,
        "isolation": isolation,
        "modes": modes,
    }


def target_bindings(repo_root, name, manifest, source_paths):
    def parse_target_binding(binding, binding_index):
        map_value(binding, f"IP manifest {name}.target_bindings[{binding_index}]")
        target = name_value(
            binding.get("target"),
            f"IP manifest {name}.target_bindings[{binding_index}].target",
        )
        protocol = stringify(binding.get("protocol"))
        width = integer(
            binding.get("data_width"),
            f"IP manifest {name}.target_bindings[{binding_index}].data_width",
        )
        domain = stringify(binding.get("clock_domain"))
        instance_module = name_value(
            binding.get("instance_module"),
            f"IP manifest {name} target binding {stringify(target)}.instance_module",
        )
        integration_owner = name_value(
            binding.get("integration_owner"),
            f"IP manifest {name} target binding {stringify(target)}.integration_owner",
        )
        if protocol not in ["axi4", "apb3", "apb4", "ahb_lite"]:
            fail_config(
                f"IP manifest {name} target binding {stringify(target)} has unsupported protocol"
            )
        if width not in [32, 64]:
            fail_config(
                f"IP manifest {name} target binding {stringify(target)} has invalid data width"
            )
        if not domain:
            fail_config(
                f"IP manifest {name} target binding {stringify(target)} is missing clock_domain"
            )
        module_pattern = re.compile(
            f"\\bmodule\\s+(?:automatic\\s+)?{stringify(re.escape(instance_module))}\\b"
        )
        if not any(
            match_pattern(Path(os.path.join(repo_root, source)).read_text(), module_pattern)
            for source in source_paths
        ):
            fail_config(
                f"IP manifest {name} target binding {stringify(target)} instance_module {stringify(instance_module)} is absent from declared sources"
            )
        owner_pattern = re.compile(
            f"\\bmodule\\s+(?:automatic\\s+)?{stringify(re.escape(integration_owner))}\\b"
        )
        if not any(
            match_pattern(Path(os.path.join(repo_root, source)).read_text(), owner_pattern)
            for source in source_paths
        ):
            fail_config(
                f"IP manifest {name} target binding {stringify(target)} integration_owner {stringify(integration_owner)} is absent from declared sources"
            )
        fabric_port = name_value(
            binding.get("fabric_port", target),
            f"IP manifest {name} target binding {stringify(target)}.fabric_port",
        )
        if "fabric_index" in binding:
            fabric_index = integer(
                binding.get("fabric_index"),
                f"IP manifest {name} target binding {stringify(target)}.fabric_index",
            )
        else:
            fabric_index = None
        if fabric_index and fabric_index < 0:
            fail_config(
                f"IP manifest {name} target binding {stringify(target)}.fabric_index must be non-negative"
            )
        capabilities = binding_capabilities(
            binding, f"IP manifest {name} target binding {stringify(target)}"
        )
        return {
            "target": target,
            "protocol": protocol,
            "data_width": width,
            "clock_domain": domain,
            "fabric_port": fabric_port,
            "fabric_index": fabric_index,
            "instance_module": instance_module,
            "integration_owner": integration_owner,
            "capabilities": capabilities,
        }

    target_bindings = [
        parse_target_binding(binding, binding_index)
        for (binding, binding_index) in enumerate_values(
            array_value(manifest.get("target_bindings", []), f"IP manifest {name}.target_bindings")
        )
    ]
    binding_names = [binding.get("target") for binding in target_bindings]
    if len(unique(binding_names)) != len(binding_names):
        fail_config(f"IP manifest {name} has duplicate target bindings")
    for fabric_port, entries in items(
        group_by(target_bindings, key=lambda binding: binding.get("fabric_port"))
    ):
        indices = [binding.get("fabric_index") for binding in entries]
        if len(entries) > 1 and any(element is None for element in indices):
            fail_config(
                f"IP manifest {name} fabric_port {stringify(fabric_port)} has multiple targets but missing fabric_index"
            )
        indexed = compact(indices)
        if len(unique(indexed)) != len(indexed):
            fail_config(
                f"IP manifest {name} fabric_port {stringify(fabric_port)} has duplicate fabric_index"
            )
    return target_bindings


def provider_classes(repo_root, name, manifest, source_paths):
    def parse_provider_class(provider, provider_index):
        map_value(provider, f"IP manifest {name}.provider_classes[{provider_index}]")
        class_name = name_value(
            provider.get("name"),
            f"IP manifest {name}.provider_classes[{provider_index}].name",
        )
        protocols = [
            stringify(element)
            for element in array_value(
                provider.get("protocols"),
                f"IP manifest {name} provider class {stringify(class_name)}.protocols",
            )
        ]
        if not protocols or any(
            protocol not in ["axi4", "apb3", "apb4", "ahb_lite"] for protocol in protocols
        ):
            fail_config(
                f"IP manifest {name} provider class {stringify(class_name)} protocols are empty or invalid"
            )
        data_widths = [
            integer(width, f"IP manifest {name} provider class {stringify(class_name)}.data_widths")
            for width in array_value(
                provider.get("data_widths"),
                f"IP manifest {name} provider class {stringify(class_name)}.data_widths",
            )
        ]
        if not data_widths or any(width not in [32, 64] for width in data_widths):
            fail_config(
                f"IP manifest {name} provider class {stringify(class_name)} data widths are empty or invalid"
            )
        instance_module = name_value(
            provider.get("instance_module"),
            f"IP manifest {name} provider class {stringify(class_name)}.instance_module",
        )
        integration_owner = name_value(
            provider.get("integration_owner", instance_module),
            f"IP manifest {name} provider class {stringify(class_name)}.integration_owner",
        )
        capabilities = binding_capabilities(
            provider, f"IP manifest {name} provider class {stringify(class_name)}"
        )
        if not has_value(capabilities):
            fail_config(
                f"IP manifest {name} provider class {stringify(class_name)} lacks capability contract"
            )
        for module_name in [instance_module, integration_owner]:
            module_pattern = re.compile(
                f"\\bmodule\\s+(?:automatic\\s+)?{stringify(re.escape(module_name))}\\b"
            )
            if not any(
                match_pattern(Path(os.path.join(repo_root, source)).read_text(), module_pattern)
                for source in source_paths
            ):
                fail_config(
                    f"IP manifest {name} provider class {stringify(class_name)} module {module_name} is absent from declared sources"
                )
        return {
            "name": class_name,
            "protocols": protocols,
            "data_widths": data_widths,
            "instance_module": instance_module,
            "integration_owner": integration_owner,
            "capabilities": capabilities,
        }

    provider_classes = [
        parse_provider_class(provider, provider_index)
        for (provider, provider_index) in enumerate_values(
            array_value(
                manifest.get("provider_classes", []), f"IP manifest {name}.provider_classes"
            )
        )
    ]
    provider_class_names = [provider.get("name") for provider in provider_classes]
    if len(unique(provider_class_names)) != len(provider_class_names):
        fail_config(f"IP manifest {name} has duplicate provider classes")
    return provider_classes
