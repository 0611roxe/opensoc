"""Parse master implementations, tool modes and core source groups."""

import os
import re
from pathlib import Path

import socgen.lib.catalog.core_configuration as core_configuration
import socgen.lib.contracts.sv_constant as sv_constant
from socgen.lib.compiler.config_values import (
    array_value,
    fail_config,
    integer,
    map_value,
    name_value,
    relative_path,
)
from socgen.lib.compiler.manifest_sources import (
    macro_value,
    repository_filelist_sources,
)
from socgen.lib.support import (
    deduplicate,
    enumerate_values,
    flat_map_values,
    has_value,
    intersection,
    items,
    lookup,
    scan,
    stringify,
    unique,
)


def _source_groups(repo_root, name, implementation):
    dependencies_from_filelist = []

    def parse_source_group(group, group_index):
        map_value(
            group,
            f"IP manifest {name}.master_implementation.source_groups[{group_index}]",
        )
        group_name = name_value(
            group.get("name"),
            f"IP manifest {name}.master_implementation.source_groups[{group_index}].name",
        )
        compile = stringify(group.get("compile", "simulation"))
        if compile not in ["simulation", "synthesis", "both"]:
            fail_config(
                f"IP manifest {name} source group {stringify(group_name)} compile mode is invalid"
            )

        def parse_file(source):
            source_path = relative_path(source)
            if not os.path.isfile(os.path.join(repo_root, source_path)):
                fail_config(
                    f"IP manifest {name} source group {stringify(group_name)} source does not exist: {stringify(source_path)}"
                )
            return source_path

        files = [
            parse_file(source)
            for source in array_value(
                group.get("files", []),
                f"IP manifest {name}.master_implementation.source_groups[{group_index}].files",
            )
        ]
        if "filelist" in group:
            filelist = relative_path(group.get("filelist"))
            files.extend(
                repository_filelist_sources(
                    repo_root,
                    filelist,
                    f"IP manifest {name} source group {stringify(group_name)} filelist",
                )
            )
            dependencies_from_filelist.append(filelist)
        deduplicate(files)
        if not files:
            fail_config(f"IP manifest {name} source group {stringify(group_name)} is empty")
        if len(unique(files)) != len(files):
            fail_config(
                f"IP manifest {name} source group {stringify(group_name)} has duplicate files"
            )
        return {"name": group_name, "compile": compile, "files": files}

    source_groups = [
        parse_source_group(group, group_index)
        for (group, group_index) in enumerate_values(
            array_value(
                implementation.get("source_groups"),
                f"IP manifest {name}.master_implementation.source_groups",
            )
        )
    ]
    group_names = [group.get("name") for group in source_groups]
    if len(unique(group_names)) != len(group_names):
        fail_config(f"IP manifest {name} has duplicate master source groups")
    return source_groups, dependencies_from_filelist


def parse_master(repo_root, path, name, manifest):
    implementation = map_value(
        manifest.get("master_implementation"), f"IP manifest {name}.master_implementation"
    )
    compatible_masters = [
        name_value(master, f"IP manifest {name}.master_implementation.compatible_masters entry")
        for master in array_value(
            implementation.get("compatible_masters"),
            f"IP manifest {name}.master_implementation.compatible_masters",
        )
    ]
    if not compatible_masters:
        fail_config(f"IP manifest {name} compatible_masters is empty")
    if len(unique(compatible_masters)) != len(compatible_masters):
        fail_config(f"IP manifest {name} compatible_masters has duplicates")
    top_module = name_value(
        implementation.get("top_module"),
        f"IP manifest {name}.master_implementation.top_module",
    )
    wrapper_module = name_value(
        implementation.get("wrapper_module"),
        f"IP manifest {name}.master_implementation.wrapper_module",
    )
    protocol = stringify(implementation.get("protocol"))
    if protocol not in ["axi4", "ahb_lite"]:
        fail_config(f"IP manifest {name} master protocol is unsupported")
    data_width = integer(
        implementation.get("data_width"),
        f"IP manifest {name}.master_implementation.data_width",
    )
    address_width = integer(
        implementation.get("address_width"),
        f"IP manifest {name}.master_implementation.address_width",
    )
    id_width = integer(
        implementation.get("id_width"), f"IP manifest {name}.master_implementation.id_width"
    )
    if data_width not in [32, 64]:
        fail_config(f"IP manifest {name} master data width is invalid")
    if address_width != 32:
        fail_config(f"IP manifest {name} master address width must be 32")
    if id_width < 0:
        fail_config(f"IP manifest {name} master ID width is invalid")
    clock_domain = name_value(
        implementation.get("clock_domain"),
        f"IP manifest {name}.master_implementation.clock_domain",
    )
    reset_polarity = stringify(implementation.get("reset_polarity"))
    if reset_polarity not in ["active_low", "active_high"]:
        fail_config(f"IP manifest {name} reset polarity is invalid")
    implementation_modes = [
        stringify(element)
        for element in array_value(
            implementation.get("modes"), f"IP manifest {name}.master_implementation.modes"
        )
    ]
    if not implementation_modes or any(
        mode not in ["simulation", "synthesis"] for mode in implementation_modes
    ):
        fail_config(f"IP manifest {name} implementation modes are empty or invalid")
    if len(unique(implementation_modes)) != len(implementation_modes):
        fail_config(f"IP manifest {name} implementation modes have duplicates")
    capabilities = [
        name_value(capability, f"IP manifest {name}.master_implementation.capability")
        for capability in array_value(
            implementation.get("capabilities", []),
            f"IP manifest {name}.master_implementation.capabilities",
        )
    ]
    if len(unique(capabilities)) != len(capabilities):
        fail_config(f"IP manifest {name} implementation capabilities have duplicates")
    define_map = map_value(
        implementation.get("defines", {}),
        f"IP manifest {name}.master_implementation.defines",
    )

    def parse_defines_by_mode(mode):
        values_ = [
            macro_value(
                macro,
                f"IP manifest {name}.master_implementation.defines.{mode}[{macro_index}]",
            )
            for (macro, macro_index) in enumerate_values(
                array_value(
                    define_map.get(mode, []),
                    f"IP manifest {name}.master_implementation.defines.{mode}",
                )
            )
        ]
        if len(unique(values_)) != len(values_):
            fail_config(f"IP manifest {name} {mode} defines have duplicates")
        return [mode, values_]

    defines_by_mode = dict(parse_defines_by_mode(mode) for mode in ["simulation", "synthesis"])

    source_groups, dependencies_from_filelist = _source_groups(repo_root, name, implementation)

    def parse_dependency(dependency):
        dependency_path = relative_path(dependency)
        if not os.path.isfile(os.path.join(repo_root, dependency_path)):
            fail_config(
                f"IP manifest {name} dependency does not exist: {stringify(dependency_path)}"
            )
        return dependency_path

    dependencies = [
        parse_dependency(dependency)
        for dependency in array_value(
            implementation.get("dependencies", []),
            f"IP manifest {name}.master_implementation.dependencies",
        )
    ]
    dependencies[:] = unique(dependencies + dependencies_from_filelist)
    required_tokens = [
        stringify(element)
        for element in array_value(
            implementation.get("required_tokens", []),
            f"IP manifest {name}.master_implementation.required_tokens",
        )
    ]
    forbidden_tokens = [
        stringify(element)
        for element in array_value(
            implementation.get("forbidden_tokens", []),
            f"IP manifest {name}.master_implementation.forbidden_tokens",
        )
    ]
    if any(not element for element in required_tokens + forbidden_tokens):
        fail_config(f"IP manifest {name} token audits contain an empty token")
    if intersection(required_tokens, forbidden_tokens):
        fail_config(f"IP manifest {name} token audits overlap")
    integration = implementation.get("integration")
    if has_value(integration):
        map_value(integration, f"IP manifest {name}.master_implementation.integration")
        integration_kind = stringify(integration.get("kind"))
        if integration_kind != "flat_axi_master":
            fail_config(f"IP manifest {name} master integration kind is invalid")
        integration["adapter_module"] = name_value(
            integration.get("adapter_module"),
            f"IP manifest {name}.master_implementation.integration.adapter_module",
        )
        for field in ["ports", "axi_ports"]:
            value = map_value(
                lookup(integration, field),
                f"IP manifest {name}.master_implementation.integration.{field}",
            )
            for role, signal in items(value):
                value[role] = name_value(
                    signal,
                    f"IP manifest {name}.master_implementation.integration.{field}.{stringify(role)}",
                )
        if "constants" in integration:
            constants = map_value(
                integration.get("constants"),
                f"IP manifest {name}.master_implementation.integration.constants",
            )

            def parse_constant(port, value):
                port_name = name_value(
                    port,
                    f"IP manifest {name}.master_implementation.integration.constants port",
                )
                try:
                    return [port_name, sv_constant.normalize(value)]
                except ValueError as error:
                    return fail_config(
                        f"IP manifest {name} integration constant {port_name} {error}"
                    )

            integration["constants"] = dict(
                parse_constant(port, value) for (port, value) in items(constants)
            )
    all_implementation_sources = unique(
        flat_map_values(group.get("files") for group in source_groups)
    )
    module_text = {
        source: Path(os.path.join(repo_root, source)).read_text()
        for source in all_implementation_sources
    }
    for module_name, field in items({top_module: "top_module", wrapper_module: "wrapper_module"}):
        pattern = re.compile(
            f"\\bmodule\\s+(?:automatic\\s+)?{stringify(re.escape(module_name))}\\b"
        )
        count = sum(len(scan(text, pattern)) for text in list(module_text.values()))
        if count != 1:
            fail_config(
                f"IP manifest {name} {field} {module_name} must be defined exactly once, found {count}"
            )
    configuration = core_configuration.validate(implementation.get("configuration"), root=repo_root)
    if has_value(configuration):
        dependencies.append(configuration["emitter"])
    return {
        "manifest_path": path,
        "root": repo_root,
        "compatible_masters": compatible_masters,
        "top_module": top_module,
        "wrapper_module": wrapper_module,
        "protocol": protocol,
        "data_width": data_width,
        "address_width": address_width,
        "id_width": id_width,
        "clock_domain": clock_domain,
        "reset_polarity": reset_polarity,
        "modes": implementation_modes,
        "capabilities": capabilities,
        "defines": defines_by_mode,
        "source_groups": source_groups,
        "dependencies": dependencies,
        "required_tokens": required_tokens,
        "forbidden_tokens": forbidden_tokens,
        "integration": integration,
        "configuration": configuration,
    }
