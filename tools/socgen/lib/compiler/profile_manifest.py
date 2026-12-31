"""Parse integration profile declarations and check their binding contracts."""

import math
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
from socgen.lib.compiler.manifest_sources import (
    environment_name,
    macro_value,
    profile_compile_source_ok,
    profile_filelist_sources,
    profile_path,
    profile_realpath,
)
from socgen.lib.compiler.target_manifest import binding_capabilities
from socgen.lib.support import (
    compact,
    enumerate_values,
    group_by,
    has_value,
    items,
    lookup,
    match_pattern,
    sorted_entries,
    stringify,
    unique,
)


def _source_roots(repo_root, name, manifest):
    def parse_source_root(entry, root_index):
        map_value(entry, f"IP manifest {name}.source_roots[{root_index}]")
        root_name = name_value(
            entry.get("name"),
            f"IP manifest {name}.source_roots[{root_index}].name",
        )
        root_kind = stringify(entry.get("kind", "external"))
        if root_kind not in ["external", "workspace"]:
            fail_config(f"IP manifest {name} source root {stringify(root_name)} has invalid kind")
        env = entry.get("env")
        root_path = entry.get("path")
        if root_kind == "external" and (not stringify(env)):
            fail_config(
                f"IP manifest {name} external source root {stringify(root_name)} must declare env"
            )
        if root_kind == "external" and root_path:
            fail_config(
                f"IP manifest {name} external source root {stringify(root_name)} cannot define path"
            )
        if has_value(env):
            environment_name(env, f"IP manifest {name} source root {stringify(root_name)}.env")
        if root_kind == "workspace" and env:
            fail_config(
                f"IP manifest {name} source root {stringify(root_name)} cannot define env for workspace root"
            )
        if root_kind == "workspace":
            root_path = profile_path(
                root_path or ".",
                f"IP manifest {name} source root {stringify(root_name)}.path",
            )
        if root_kind == "workspace":
            profile_realpath(
                repo_root,
                root_path,
                f"IP manifest {name} source root {stringify(root_name)}",
                directory=True,
            )
        return {
            "name": root_name,
            "kind": root_kind,
            "path": root_path,
            "env": stringify(env) if env is not None else None,
            "required": entry.get("required", True) is True,
        }

    source_roots = [
        parse_source_root(entry, root_index)
        for (entry, root_index) in enumerate_values(
            array_value(manifest.get("source_roots", []), f"IP manifest {name}.source_roots")
        )
    ]
    root_names = ["workspace"] + [entry.get("name") for entry in source_roots]
    if len(unique(root_names)) != len(root_names):
        fail_config(f"IP manifest {name} has duplicate source roots")
    external_envs = [
        entry
        for entry in (entry.get("env") for entry in source_roots)
        if entry is not None and entry is not False
    ]
    if len(unique(external_envs)) != len(external_envs):
        fail_config(f"IP manifest {name} has duplicate source root environments")
    return source_roots, root_names


def _source_groups(repo_root, name, manifest, root_names):
    def parse_source_group(group, group_index):
        map_value(group, f"IP manifest {name}.source_groups[{group_index}]")
        group_name = name_value(
            group.get("name"),
            f"IP manifest {name}.source_groups[{group_index}].name",
        )
        group_root = name_value(
            group.get("root"),
            f"IP manifest {name}.source_groups[{group_index}].root",
        )
        if group_root not in root_names:
            fail_config(
                f"IP manifest {name} source group {stringify(group_name)} refers to unknown root {stringify(group_root)}"
            )
        if has_value(group.get("filelist")):
            filelist = profile_path(
                group.get("filelist"),
                f"IP manifest {name} source group {stringify(group_name)}.filelist",
            )
        else:
            filelist = None
        if has_value(filelist):
            filelist_root = profile_path(
                group.get("filelist_root", os.path.dirname(filelist)),
                f"IP manifest {name} source group {stringify(group_name)}.filelist_root",
            )
        else:
            filelist_root = None

        def parse_file(source, source_index):
            label = f"IP manifest {name}.source_groups[{group_index}].files[{source_index}]"
            path_value = profile_path(source, label)
            if group_root == "workspace":
                if not os.path.isfile(os.path.join(repo_root, path_value)):
                    fail_config(
                        f"IP manifest {name} source group {stringify(group_name)} source does not exist: {stringify(path_value)}"
                    )
            return path_value

        files = [
            parse_file(source, source_index)
            for (source, source_index) in enumerate_values(
                array_value(
                    group.get("files", []),
                    f"IP manifest {name}.source_groups[{group_index}].files",
                )
            )
        ]
        filelist_files = []
        filelist_dependencies = []
        if filelist and group_root == "workspace":
            (filelist_files, filelist_dependencies) = profile_filelist_sources(
                repo_root,
                filelist,
                filelist_root,
                f"IP manifest {name} source group {stringify(group_name)}",
            )
        files = unique(files + filelist_files)

        def parse_explicit_dependency(dependency, dependency_index):
            label = (
                f"IP manifest {name}.source_groups[{group_index}].dependencies[{dependency_index}]"
            )
            path_value = profile_path(dependency, label)
            if group_root == "workspace":
                if not os.path.isfile(os.path.join(repo_root, path_value)):
                    fail_config(
                        f"IP manifest {name} source group {stringify(group_name)} dependency does not exist: {stringify(path_value)}"
                    )
            return path_value

        explicit_dependencies = [
            parse_explicit_dependency(dependency, dependency_index)
            for (dependency, dependency_index) in enumerate_values(
                array_value(
                    group.get("dependencies", []),
                    f"IP manifest {name}.source_groups[{group_index}].dependencies",
                )
            )
        ]
        for dependency in filelist_dependencies:
            if not os.path.isfile(os.path.join(repo_root, dependency)):
                fail_config(
                    f"IP manifest {name} source group {stringify(group_name)} dependency does not exist: {stringify(dependency)}"
                )
        compile_files = [source for source in files if profile_compile_source_ok(source)]
        non_compile_files = [source for source in files if not profile_compile_source_ok(source)]
        compile_mode = stringify(group.get("compile", "simulation"))
        if compile_mode not in ["simulation", "synthesis", "both"]:
            fail_config(
                f"IP manifest {name} source group {stringify(group_name)}.compile must be simulation, synthesis, or both"
            )
        return {
            "name": group_name,
            "root": group_root,
            "files": compile_files,
            "dependencies": unique(
                explicit_dependencies + non_compile_files + filelist_dependencies
            ),
            "filelist": filelist,
            "filelist_root": filelist_root,
            "compile": compile_mode,
            "required": group.get("required", True) is True,
        }

    source_groups = [
        parse_source_group(group, group_index)
        for (group, group_index) in enumerate_values(
            array_value(manifest.get("source_groups", []), f"IP manifest {name}.source_groups")
        )
    ]
    group_names = [group.get("name") for group in source_groups]
    if len(unique(group_names)) != len(group_names):
        fail_config(f"IP manifest {name} has duplicate source groups")
    return source_groups, group_names


def _includes_and_defines(repo_root, name, manifest, root_names, source_roots):
    def parse_include(entry, include_index):
        map_value(entry, f"IP manifest {name}.includes[{include_index}]")
        include_root = name_value(
            entry.get("root"),
            f"IP manifest {name}.includes[{include_index}].root",
        )
        if include_root not in root_names:
            fail_config(
                f"IP manifest {name} include refers to unknown root {stringify(include_root)}"
            )
        path_value = profile_path(
            entry.get("path"),
            f"IP manifest {name}.includes[{include_index}].path",
        )
        if include_root == "workspace":
            if not os.path.isdir(os.path.join(repo_root, path_value)):
                fail_config(f"IP manifest {name} include does not exist: {stringify(path_value)}")
        if include_root == "workspace":
            root_spec = {"required": True}
        else:
            root_spec = next(
                (root for root in source_roots if root.get("name") == include_root), None
            )
        return {
            "root": include_root,
            "path": path_value,
            "required": entry.get("required", root_spec["required"]) is True,
        }

    includes = [
        parse_include(entry, include_index)
        for (entry, include_index) in enumerate_values(
            array_value(manifest.get("includes", []), f"IP manifest {name}.includes")
        )
    ]
    defines = [
        macro_value(macro, f"IP manifest {name}.defines[{macro_index}]")
        for (macro, macro_index) in enumerate_values(
            array_value(manifest.get("defines", []), f"IP manifest {name}.defines")
        )
    ]
    synthesis_defines = [
        macro_value(macro, f"IP manifest {name}.synthesis_defines[{macro_index}]")
        for (macro, macro_index) in enumerate_values(
            array_value(
                manifest.get("synthesis_defines", []),
                f"IP manifest {name}.synthesis_defines",
            )
        )
    ]
    return includes, defines, synthesis_defines


def _target_bindings(repo_root, name, manifest, source_groups, group_names):
    def parse_target_binding(binding, binding_index):
        map_value(binding, f"IP manifest {name}.target_bindings[{binding_index}]")
        target = name_value(
            binding.get("target"),
            f"IP manifest {name}.target_bindings[{binding_index}].target",
        )
        protocol = stringify(binding.get("protocol"))
        width = integer(
            binding.get("data_width"),
            f"IP manifest {name} target binding {stringify(target)}.data_width",
        )
        clock_domain = name_value(
            binding.get("clock_domain"),
            f"IP manifest {name} target binding {stringify(target)}.clock_domain",
        )
        reset_signal = name_value(
            binding.get("reset_signal"),
            f"IP manifest {name} target binding {stringify(target)}.reset_signal",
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
        instance_module = name_value(
            binding.get("instance_module"),
            f"IP manifest {name} target binding {stringify(target)}.instance_module",
        )
        source_group = name_value(
            binding.get("source_group"),
            f"IP manifest {name} target binding {stringify(target)}.source_group",
        )
        if protocol not in ["axi4", "apb3", "apb4", "ahb_lite"]:
            fail_config(
                f"IP manifest {name} target binding {stringify(target)} has unsupported protocol"
            )
        if width not in [32, 64]:
            fail_config(
                f"IP manifest {name} target binding {stringify(target)} has invalid data width"
            )
        if source_group not in group_names:
            fail_config(
                f"IP manifest {name} target binding {stringify(target)} refers to unknown source group {stringify(source_group)}"
            )
        capabilities = binding_capabilities(
            binding, f"IP manifest {name} target binding {stringify(target)}"
        )
        return {
            "target": target,
            "protocol": protocol,
            "data_width": width,
            "clock_domain": clock_domain,
            "reset_signal": reset_signal,
            "fabric_port": fabric_port,
            "fabric_index": fabric_index,
            "instance_module": instance_module,
            "source_group": source_group,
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
        fail_config(f"IP manifest {name} has duplicate integration target bindings")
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
    source_group_by_name = {group.get("name"): group for group in source_groups}
    for binding in target_bindings:
        group = source_group_by_name[binding.get("source_group")]
        if group.get("root") == "workspace":
            module_pattern = re.compile(
                f"\\bmodule\\s+(?:automatic\\s+)?{stringify(re.escape(binding.get('instance_module')))}\\b"
            )
            defined = any(
                match_pattern(Path(os.path.join(repo_root, source)).read_text(), module_pattern)
                for source in group.get("files")
            )
            if not has_value(defined):
                fail_config(
                    f"IP manifest {name} target binding {stringify(binding.get('target'))} instance_module {stringify(binding.get('instance_module'))} is absent from workspace source group {stringify(group.get('name'))}"
                )
    return target_bindings


def _interrupt_bindings(name, manifest):
    def parse_irq_binding(binding, binding_index):
        map_value(binding, f"IP manifest {name}.irq_bindings[{binding_index}]")
        irq_name = name_value(
            binding.get("name"),
            f"IP manifest {name}.irq_bindings[{binding_index}].name",
        )
        source = integer(
            binding.get("source"),
            f"IP manifest {name}.irq_bindings[{binding_index}].source",
        )
        if not source > 0:
            fail_config(f"IP manifest {name} IRQ {stringify(irq_name)} source must be positive")
        owner = name_value(
            binding.get("owner"), f"IP manifest {name} IRQ {stringify(irq_name)}.owner"
        )
        clock_domain = name_value(
            binding.get("clock_domain"),
            f"IP manifest {name} IRQ {stringify(irq_name)}.clock_domain",
        )
        sync_chain = [
            name_value(stage, f"IP manifest {name} IRQ {stringify(irq_name)}.sync_chain stage")
            for stage in array_value(
                binding.get("sync_chain", []),
                f"IP manifest {name} IRQ {stringify(irq_name)}.sync_chain",
            )
        ]
        if not sync_chain:
            fail_config(f"IP manifest {name} IRQ {stringify(irq_name)} sync_chain is empty")
        return {
            "name": irq_name,
            "source": source,
            "owner": owner,
            "clock_domain": clock_domain,
            "sync_chain": sync_chain,
            "plic_target": stringify(binding.get("plic_target", "machine_external")),
        }

    irq_bindings = [
        parse_irq_binding(binding, binding_index)
        for (binding, binding_index) in enumerate_values(
            array_value(manifest.get("irq_bindings", []), f"IP manifest {name}.irq_bindings")
        )
    ]
    irq_sources = [binding.get("source") for binding in irq_bindings]
    if len(unique(irq_sources)) != len(irq_sources):
        fail_config(f"IP manifest {name} has duplicate integration IRQ sources")
    return irq_bindings


def _clock_bindings(name, manifest):
    def parse_clock_reset_binding(binding, binding_index):
        map_value(binding, f"IP manifest {name}.clock_reset_bindings[{binding_index}]")
        domain = name_value(
            binding.get("domain"),
            f"IP manifest {name}.clock_reset_bindings[{binding_index}].domain",
        )
        clock = name_value(binding.get("clock"), f"IP manifest {name} clock {domain}.clock")
        reset = name_value(binding.get("reset"), f"IP manifest {name} clock {domain}.reset")
        source = name_value(binding.get("source"), f"IP manifest {name} clock {domain}.source")
        reset_owner = name_value(
            binding.get("reset_owner", source),
            f"IP manifest {name} clock {domain}.reset_owner",
        )
        return {
            "domain": domain,
            "clock": clock,
            "reset": reset,
            "source": source,
            "reset_owner": reset_owner,
        }

    clock_reset_bindings = [
        parse_clock_reset_binding(binding, binding_index)
        for (binding, binding_index) in enumerate_values(
            array_value(
                manifest.get("clock_reset_bindings", []),
                f"IP manifest {name}.clock_reset_bindings",
            )
        )
    ]
    clock_names = [binding.get("domain") for binding in clock_reset_bindings]
    if len(unique(clock_names)) != len(clock_names):
        fail_config(f"IP manifest {name} has duplicate clock/reset domains")

    def parse_clock_constraint(binding, binding_index):
        map_value(binding, f"IP manifest {name}.clock_constraints[{binding_index}]")
        domain = name_value(
            binding.get("domain"),
            f"IP manifest {name}.clock_constraints[{binding_index}].domain",
        )
        if domain not in clock_names:
            fail_config(f"IP manifest {name} clock constraint {domain} is not declared")
        try:
            period_ns = float(binding["period_ns"])
        except (ValueError, TypeError, KeyError):
            fail_config(
                f"IP manifest {name} clock constraint {domain}.period_ns must be a positive number"
            )
        if not (math.isfinite(period_ns) and period_ns > 0):
            fail_config(
                f"IP manifest {name} clock constraint {domain}.period_ns must be finite and positive"
            )
        virtual = binding.get("virtual", False)
        if not isinstance(virtual, bool):
            fail_config(f"IP manifest {name} clock constraint {domain}.virtual must be boolean")
        port = binding.get("port")
        if has_value(virtual):
            if port is not None:
                fail_config(
                    f"IP manifest {name} virtual clock constraint {domain} must not specify port"
                )
        else:
            port = name_value(port, f"IP manifest {name} clock constraint {domain}.port")
        return {"domain": domain, "period_ns": period_ns, "virtual": virtual, "port": port}

    clock_constraints = [
        parse_clock_constraint(binding, binding_index)
        for (binding, binding_index) in enumerate_values(
            array_value(
                manifest.get("clock_constraints", []),
                f"IP manifest {name}.clock_constraints",
            )
        )
    ]
    constraint_domains = [binding.get("domain") for binding in clock_constraints]
    if len(unique(constraint_domains)) != len(constraint_domains):
        fail_config(f"IP manifest {name} has duplicate clock constraints")
    if sorted_entries(constraint_domains) != sorted_entries(clock_names):
        fail_config(f"IP manifest {name} clock constraints do not cover all clock/reset domains")
    physical_ports = [
        binding.get("port")
        for binding in [binding for binding in clock_constraints if not binding.get("virtual")]
    ]
    if len(unique(physical_ports)) != len(physical_ports):
        fail_config(f"IP manifest {name} clock constraints reuse a top-level port")
    return clock_reset_bindings, clock_names, clock_constraints


def _top_bindings(name, manifest):
    def parse_top_binding(top, top_index):
        map_value(top, f"IP manifest {name}.top_bindings[{top_index}]")
        top_name = name_value(top.get("name"), f"IP manifest {name}.top_bindings[{top_index}].name")
        module_name = name_value(
            top.get("module"), f"IP manifest {name} top {stringify(top_name)}.module"
        )
        testbench = name_value(
            top.get("testbench"), f"IP manifest {name} top {stringify(top_name)}.testbench"
        )
        marker = stringify(top.get("pass_marker"))
        if not match_pattern(marker, re.compile("\\A[A-Z][A-Z0-9_]*\\Z")):
            fail_config(f"IP manifest {name} top {stringify(top_name)}.pass_marker is missing")
        return {
            "name": top_name,
            "module": module_name,
            "testbench": testbench,
            "pass_marker": marker,
        }

    top_bindings = [
        parse_top_binding(top, top_index)
        for (top, top_index) in enumerate_values(
            array_value(manifest.get("top_bindings", []), f"IP manifest {name}.top_bindings")
        )
    ]
    top_names = [top.get("name") for top in top_bindings]
    if len(unique(top_names)) != len(top_names):
        fail_config(f"IP manifest {name} has duplicate top bindings")
    return top_bindings


def parse_profile(repo_root, path, name, manifest, schema):
    """Validate the schema and local sources without loading external roots."""
    profile_version = integer(
        manifest.get("profile_version"), f"IP manifest {name}.profile_version"
    )
    if profile_version != 1:
        fail_config(f"IP manifest {name} has unsupported profile_version")
    tool = map_value(manifest.get("tool"), f"IP manifest {name}.tool")
    for field in ["vendor", "simulator", "language"]:
        if not stringify(lookup(tool, field)):
            fail_config(f"IP manifest {name}.tool.{field} is missing")

    source_roots, root_names = _source_roots(repo_root, name, manifest)
    source_groups, group_names = _source_groups(repo_root, name, manifest, root_names)
    includes, defines, synthesis_defines = _includes_and_defines(
        repo_root, name, manifest, root_names, source_roots
    )
    target_bindings = _target_bindings(repo_root, name, manifest, source_groups, group_names)
    irq_bindings = _interrupt_bindings(name, manifest)
    clock_reset_bindings, clock_names, clock_constraints = _clock_bindings(name, manifest)
    top_bindings = _top_bindings(name, manifest)
    local = [group for group in source_groups if group["root"] == "workspace"]
    local_profile_sources = unique(source for group in local for source in group["files"])
    local_profile_dependencies = unique(path for group in local for path in group["dependencies"])
    profile = {
        "name": name,
        "manifest_path": path,
        "version": profile_version,
        "tool": tool,
        "source_roots": source_roots,
        "source_groups": source_groups,
        "includes": includes,
        "defines": defines,
        "synthesis_defines": synthesis_defines,
        "target_bindings": target_bindings,
        "irq_bindings": irq_bindings,
        "clock_reset_bindings": clock_reset_bindings,
        "clock_constraints": clock_constraints,
        "top_bindings": top_bindings,
        "dependencies": local_profile_dependencies,
    }
    return {
        "path": path,
        "schema": schema,
        "name": name,
        "kind": "integration_profile",
        "interfaces": [],
        "clocks": clock_names,
        "resets": [binding.get("reset") for binding in clock_reset_bindings],
        "sources": local_profile_sources,
        "include_dirs": [],
        "profile_dependencies": local_profile_dependencies,
        "target_bindings": [],
        "provider_classes": [],
        "integration_profile": profile,
    }
