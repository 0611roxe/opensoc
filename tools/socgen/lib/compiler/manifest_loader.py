"""Resolve IP manifests, capabilities and integration profiles before emission."""

import math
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
    stringify_keys,
)
from socgen.lib.support import (
    absolute_path,
    basename,
    compact,
    deduplicate,
    enumerate_values,
    file_hash,
    flat_map_values,
    flatten,
    group_by,
    has_value,
    intersection,
    items,
    lookup,
    match_pattern,
    read_yaml_text,
    realpath,
    scan,
    sorted_entries,
    split_text,
    stringify,
    translate,
    unique,
)


def profile_path(path, label):
    value = stringify(path)
    if not value or value.startswith("/"):
        fail_config(f"{label} must be a relative path")
    if ".." in split_text(value, "/"):
        fail_config(f"{label} must not contain parent traversal: {stringify(value)}")
    return value


def environment_name(value, label):
    name = stringify(value)
    if not match_pattern(name, re.compile("\\A[A-Z][A-Z0-9_]*\\Z")):
        fail_config(f"{label} must be an environment variable name")
    return name


def macro_value(value, label):
    macro = stringify(value)
    if not match_pattern(macro, re.compile("\\A[A-Z][A-Z0-9_]*(?:=[^\\s]+)?\\Z")):
        fail_config(f"{label} must be a macro name or NAME=value")
    return macro


def profile_realpath(root_path, relative, label, *, directory=False):
    root_real = realpath(root_path)
    candidate = absolute_path(relative, root_real)
    if not (
        candidate == root_real or candidate.startswith(f"{stringify(root_real)}{stringify(os.sep)}")
    ):
        fail_config(f"{label} escapes resolved root")
    if not os.path.exists(candidate):
        fail_config(f"{label} does not exist: {stringify(relative)}")
    resolved = realpath(candidate)
    if not (
        resolved == root_real or resolved.startswith(f"{stringify(root_real)}{stringify(os.sep)}")
    ):
        fail_config(f"{label} resolves outside root: {stringify(relative)}")
    if has_value(directory):
        if not os.path.isdir(resolved):
            fail_config(f"{label} is not a directory: {stringify(relative)}")
    elif not os.path.isfile(resolved):
        fail_config(f"{label} is not a file: {stringify(relative)}")
    return resolved


def profile_compile_source_ok(path):
    return match_pattern(stringify(path), re.compile("\\.(?:v|sv|vhd|vhdl)\\Z", re.I))


def profile_filelist_sources(root_path, filelist, filelist_root, label):
    root_real = realpath(root_path)
    list_real = profile_realpath(root_real, filelist, f"{label} filelist")
    base_real = profile_realpath(root_real, filelist_root, f"{label} filelist_root", directory=True)

    def build_entry(raw_line):
        line = raw_line.strip()
        if not line or line.startswith(("//", "#", ";", "+incdir+")):
            return None
        line = line.removeprefix('"').removesuffix('"')
        relative_entry = basename(stringify(lookup(split_text(line, re.compile("\\s+"), 2), 0)))
        if not stringify(relative_entry):
            fail_config(f"{label} filelist contains invalid entry: {stringify(raw_line)}")
        candidate = stringify(
            os.path.relpath(Path(os.path.join(base_real, relative_entry)), Path(root_real))
        )
        candidate = translate(candidate, "\\", "/")
        profile_path(candidate, f"{label} filelist entry")
        profile_realpath(root_real, candidate, f"{label} filelist entry")
        return candidate

    entries = unique(
        [
            entry
            for entry in (
                build_entry(raw_line) for raw_line in Path(list_real).read_text().splitlines()
            )
            if entry is not None and entry is not False
        ]
    )
    if not entries:
        fail_config(f"{label} filelist has no source entries")
    return [
        [path for path in entries if profile_compile_source_ok(path)],
        [path for path in entries if not profile_compile_source_ok(path)],
    ]


def repository_filelist_sources(repo_root, filelist, label):
    list_path = os.path.join(repo_root, filelist)
    if not os.path.isfile(list_path):
        fail_config(f"{label} does not exist: {stringify(filelist)}")

    def build_raw_line(raw_line, line_index):
        line = raw_line.strip()
        if not line or line.startswith(("//", "#", ";", "+incdir+", "+define+")):
            return None
        if match_pattern(line, re.compile("\\s")):
            fail_config(f"{label}:{stringify(line_index + 1)} contains options or whitespace")
        source = relative_path(line)
        if not profile_compile_source_ok(source):
            fail_config(
                f"{label}:{stringify(line_index + 1)} is not an HDL source: {stringify(source)}"
            )
        if not os.path.isfile(os.path.join(repo_root, source)):
            fail_config(
                f"{label}:{stringify(line_index + 1)} source does not exist: {stringify(source)}"
            )
        return source

    return [
        entry
        for entry in (
            build_raw_line(raw_line, line_index)
            for (raw_line, line_index) in enumerate_values(Path(list_path).read_text().splitlines())
        )
        if entry is not None and entry is not False
    ]


def profile_group_filelist(group, root_path, label):
    if not has_value(group.get("filelist")):
        return [[], []]
    return profile_filelist_sources(
        root_path, group.get("filelist"), group.get("filelist_root"), label
    )


def resolve_integration_profiles(repo_root, profiles):

    def build_profile(profile):
        profile_name = profile.get("name")
        root_specs = [
            {"name": "workspace", "kind": "workspace", "path": ".", "env": None, "required": True},
            *profile.get("source_roots"),
        ]
        roots = {}

        def build_root_record(spec):
            if spec.get("kind") == "workspace":
                resolved_path = profile_realpath(
                    repo_root,
                    spec.get("path", "."),
                    f"integration profile {stringify(profile_name)} root {stringify(spec.get('name'))}",
                    directory=True,
                )
                status = "resolved"
            else:
                env_name = stringify(spec.get("env"))
                raw_path = stringify(lookup(os.environ, env_name))
                if not raw_path:
                    if has_value(spec.get("required")):
                        fail_config(
                            f"integration profile {stringify(profile_name)} required root {stringify(spec.get('name'))} is not set ({stringify(env_name)})"
                        )
                    roots[spec.get("name")] = None
                    status = "skipped_missing_env"
                    resolved_path = None
                else:
                    if not os.path.isabs(Path(raw_path)):
                        fail_config(
                            f"integration profile {stringify(profile_name)} root {stringify(spec.get('name'))} must be absolute: {stringify(raw_path)}"
                        )
                    if not os.path.isdir(raw_path):
                        fail_config(
                            f"integration profile {stringify(profile_name)} root {stringify(spec.get('name'))} does not exist: {stringify(raw_path)}"
                        )
                    resolved_path = realpath(raw_path)
                    status = "resolved"
            roots[spec.get("name")] = resolved_path
            return {
                "name": spec.get("name"),
                "kind": spec.get("kind"),
                "path": spec.get("path"),
                "env": spec.get("env"),
                "required": spec.get("required"),
                "resolved_path": resolved_path,
                "status": status,
            }

        root_records = [build_root_record(spec) for spec in root_specs]
        resolved_includes = []
        for include_entry in profile.get("includes"):
            root_path = lookup(roots, include_entry.get("root"))
            if root_path is None:
                if has_value(include_entry.get("required")):
                    fail_config(
                        f"integration profile {stringify(profile_name)} required include root {stringify(include_entry.get('root'))} is unavailable"
                    )
                resolved_includes.append(
                    {
                        "root": include_entry.get("root"),
                        "path": include_entry.get("path"),
                        "required": False,
                        "status": "skipped_missing_root",
                    }
                )
                continue
            resolved_path = profile_realpath(
                root_path,
                include_entry.get("path"),
                f"integration profile {stringify(profile_name)} include",
                directory=True,
            )
            resolved_includes.append(
                {
                    "root": include_entry.get("root"),
                    "path": include_entry.get("path"),
                    "required": include_entry.get("required"),
                    "status": "resolved",
                    "resolved_path": resolved_path,
                }
            )
        resolved_groups = []
        for group in profile.get("source_groups"):
            root_path = lookup(roots, group.get("root"))
            if root_path is None:
                if has_value(group.get("required")):
                    fail_config(
                        f"integration profile {stringify(profile_name)} required source group {stringify(group.get('name'))} root {stringify(group.get('root'))} is unavailable"
                    )
                resolved_groups.append(
                    {
                        "name": group.get("name"),
                        "root": group.get("root"),
                        "compile": group.get("compile"),
                        "required": group.get("required"),
                        "status": "skipped_missing_root",
                        "files": [],
                    }
                )
                continue
            (filelist_sources, filelist_dependencies) = profile_group_filelist(
                group,
                root_path,
                f"integration profile {stringify(profile_name)} source {stringify(group.get('name'))}",
            )
            compile_files = unique(group.get("files") + filelist_sources)
            dependency_files = unique(group.get("dependencies") + filelist_dependencies)

            def build_resolved_file(relative):
                resolved_path = profile_realpath(
                    root_path,
                    relative,
                    f"integration profile {stringify(profile_name)} source {stringify(group.get('name'))}",
                )
                return {
                    "path": relative,
                    "resolved_path": resolved_path,
                    "bytes": os.path.getsize(resolved_path),
                    "sha256": file_hash(resolved_path),
                }

            resolved_files = [build_resolved_file(relative) for relative in compile_files]

            def build_resolved_dependency(relative):
                resolved_path = profile_realpath(
                    root_path,
                    relative,
                    f"integration profile {stringify(profile_name)} dependency {stringify(group.get('name'))}",
                )
                return {
                    "path": relative,
                    "resolved_path": resolved_path,
                    "bytes": os.path.getsize(resolved_path),
                    "sha256": file_hash(resolved_path),
                }

            resolved_dependencies = [
                build_resolved_dependency(relative) for relative in dependency_files
            ]
            resolved_filelist = None
            if has_value(group.get("filelist")):
                resolved_filelist = {
                    "path": group.get("filelist"),
                    "root": group.get("filelist_root"),
                    "resolved_path": profile_realpath(
                        root_path,
                        group.get("filelist"),
                        f"integration profile {stringify(profile_name)} filelist {stringify(group.get('name'))}",
                    ),
                    "sha256": file_hash(
                        profile_realpath(
                            root_path,
                            group.get("filelist"),
                            f"integration profile {stringify(profile_name)} filelist {stringify(group.get('name'))}",
                        )
                    ),
                }
            resolved_groups.append(
                {
                    "name": group.get("name"),
                    "root": group.get("root"),
                    "compile": group.get("compile"),
                    "required": group.get("required"),
                    "status": "resolved",
                    "files": resolved_files,
                    "dependencies": resolved_dependencies,
                    "filelist": resolved_filelist,
                }
            )
        return {
            "name": profile_name,
            "version": profile.get("version"),
            "tool": stringify_keys(profile.get("tool")),
            "status": "resolved",
            "roots": root_records,
            "includes": resolved_includes,
            "defines": profile.get("defines"),
            "synthesis_defines": profile.get("synthesis_defines"),
            "source_groups": resolved_groups,
            "target_bindings": stringify_keys(profile.get("target_bindings")),
            "irq_bindings": stringify_keys(profile.get("irq_bindings")),
            "clock_reset_bindings": stringify_keys(profile.get("clock_reset_bindings")),
            "clock_constraints": stringify_keys(profile.get("clock_constraints")),
            "top_bindings": stringify_keys(profile.get("top_bindings")),
        }

    return [build_profile(profile) for profile in profiles]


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


def load_ip_manifests(repo_root, paths):
    manifests = array_value(paths, "ip_manifests")
    names = []

    def parse_manifest_path(manifest_path, index):
        path = relative_path(manifest_path)
        absolute = os.path.join(repo_root, path)
        if not os.path.isfile(absolute):
            fail_config(f"IP manifest does not exist: {path}")
        manifest = read_yaml_text(Path(absolute).read_text())
        map_value(manifest, f"ip_manifest[{index}]")
        schema = integer(manifest.get("schema"), f"IP manifest {path}.schema")
        if schema != 1:
            fail_config(f"IP manifest {path} has unsupported schema")
        name = name_value(manifest.get("name"), f"IP manifest {path}.name")
        if name in names:
            fail_config(f"duplicate IP manifest {name}")
        names.append(name)
        kind = stringify(manifest.get("kind"))
        if kind not in [
            "rtl",
            "simulation",
            "vendor",
            "integration_profile",
            "master_implementation_provider",
        ]:
            fail_config(f"IP manifest {name} has invalid kind")
        if kind == "integration_profile":
            profile_version = integer(
                manifest.get("profile_version"), f"IP manifest {name}.profile_version"
            )
            if profile_version != 1:
                fail_config(f"IP manifest {name} has unsupported profile_version")
            tool = map_value(manifest.get("tool"), f"IP manifest {name}.tool")
            for field in ["vendor", "simulator", "language"]:
                if not stringify(lookup(tool, field)):
                    fail_config(f"IP manifest {name}.tool.{field} is missing")

            def parse_source_root(entry, root_index):
                map_value(entry, f"IP manifest {name}.source_roots[{stringify(root_index)}]")
                root_name = name_value(
                    entry.get("name"),
                    f"IP manifest {name}.source_roots[{stringify(root_index)}].name",
                )
                root_kind = stringify(entry.get("kind", "external"))
                if root_kind not in ["external", "workspace"]:
                    fail_config(
                        f"IP manifest {name} source root {stringify(root_name)} has invalid kind"
                    )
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
                    environment_name(
                        env, f"IP manifest {name} source root {stringify(root_name)}.env"
                    )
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
                    array_value(
                        manifest.get("source_roots", []), f"IP manifest {name}.source_roots"
                    )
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

            def parse_source_group(group, group_index):
                map_value(group, f"IP manifest {name}.source_groups[{stringify(group_index)}]")
                group_name = name_value(
                    group.get("name"),
                    f"IP manifest {name}.source_groups[{stringify(group_index)}].name",
                )
                group_root = name_value(
                    group.get("root"),
                    f"IP manifest {name}.source_groups[{stringify(group_index)}].root",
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
                    label = f"IP manifest {name}.source_groups[{stringify(group_index)}].files[{stringify(source_index)}]"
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
                            f"IP manifest {name}.source_groups[{stringify(group_index)}].files",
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
                    label = f"IP manifest {name}.source_groups[{stringify(group_index)}].dependencies[{stringify(dependency_index)}]"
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
                            f"IP manifest {name}.source_groups[{stringify(group_index)}].dependencies",
                        )
                    )
                ]
                for dependency in filelist_dependencies:
                    if not os.path.isfile(os.path.join(repo_root, dependency)):
                        fail_config(
                            f"IP manifest {name} source group {stringify(group_name)} dependency does not exist: {stringify(dependency)}"
                        )
                compile_files = [source for source in files if profile_compile_source_ok(source)]
                non_compile_files = [
                    source for source in files if not profile_compile_source_ok(source)
                ]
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
                    array_value(
                        manifest.get("source_groups", []), f"IP manifest {name}.source_groups"
                    )
                )
            ]
            group_names = [group.get("name") for group in source_groups]
            if len(unique(group_names)) != len(group_names):
                fail_config(f"IP manifest {name} has duplicate source groups")

            def parse_include(entry, include_index):
                map_value(entry, f"IP manifest {name}.includes[{stringify(include_index)}]")
                include_root = name_value(
                    entry.get("root"),
                    f"IP manifest {name}.includes[{stringify(include_index)}].root",
                )
                if include_root not in root_names:
                    fail_config(
                        f"IP manifest {name} include refers to unknown root {stringify(include_root)}"
                    )
                path_value = profile_path(
                    entry.get("path"),
                    f"IP manifest {name}.includes[{stringify(include_index)}].path",
                )
                if include_root == "workspace":
                    if not os.path.isdir(os.path.join(repo_root, path_value)):
                        fail_config(
                            f"IP manifest {name} include does not exist: {stringify(path_value)}"
                        )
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
                macro_value(macro, f"IP manifest {name}.defines[{stringify(macro_index)}]")
                for (macro, macro_index) in enumerate_values(
                    array_value(manifest.get("defines", []), f"IP manifest {name}.defines")
                )
            ]
            synthesis_defines = [
                macro_value(
                    macro, f"IP manifest {name}.synthesis_defines[{stringify(macro_index)}]"
                )
                for (macro, macro_index) in enumerate_values(
                    array_value(
                        manifest.get("synthesis_defines", []),
                        f"IP manifest {name}.synthesis_defines",
                    )
                )
            ]

            def parse_target_binding(binding, binding_index):
                map_value(
                    binding, f"IP manifest {name}.target_bindings[{stringify(binding_index)}]"
                )
                target = name_value(
                    binding.get("target"),
                    f"IP manifest {name}.target_bindings[{stringify(binding_index)}].target",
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
                    array_value(
                        manifest.get("target_bindings", []), f"IP manifest {name}.target_bindings"
                    )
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
                        match_pattern(
                            Path(os.path.join(repo_root, source)).read_text(), module_pattern
                        )
                        for source in group.get("files")
                    )
                    if not has_value(defined):
                        fail_config(
                            f"IP manifest {name} target binding {stringify(binding.get('target'))} instance_module {stringify(binding.get('instance_module'))} is absent from workspace source group {stringify(group.get('name'))}"
                        )

            def parse_irq_binding(binding, binding_index):
                map_value(binding, f"IP manifest {name}.irq_bindings[{stringify(binding_index)}]")
                irq_name = name_value(
                    binding.get("name"),
                    f"IP manifest {name}.irq_bindings[{stringify(binding_index)}].name",
                )
                source = integer(
                    binding.get("source"),
                    f"IP manifest {name}.irq_bindings[{stringify(binding_index)}].source",
                )
                if not source > 0:
                    fail_config(
                        f"IP manifest {name} IRQ {stringify(irq_name)} source must be positive"
                    )
                owner = name_value(
                    binding.get("owner"), f"IP manifest {name} IRQ {stringify(irq_name)}.owner"
                )
                clock_domain = name_value(
                    binding.get("clock_domain"),
                    f"IP manifest {name} IRQ {stringify(irq_name)}.clock_domain",
                )
                sync_chain = [
                    name_value(
                        stage, f"IP manifest {name} IRQ {stringify(irq_name)}.sync_chain stage"
                    )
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
                    array_value(
                        manifest.get("irq_bindings", []), f"IP manifest {name}.irq_bindings"
                    )
                )
            ]
            irq_sources = [binding.get("source") for binding in irq_bindings]
            if len(unique(irq_sources)) != len(irq_sources):
                fail_config(f"IP manifest {name} has duplicate integration IRQ sources")

            def parse_clock_reset_binding(binding, binding_index):
                map_value(
                    binding, f"IP manifest {name}.clock_reset_bindings[{stringify(binding_index)}]"
                )
                domain = name_value(
                    binding.get("domain"),
                    f"IP manifest {name}.clock_reset_bindings[{stringify(binding_index)}].domain",
                )
                clock = name_value(binding.get("clock"), f"IP manifest {name} clock {domain}.clock")
                reset = name_value(binding.get("reset"), f"IP manifest {name} clock {domain}.reset")
                source = name_value(
                    binding.get("source"), f"IP manifest {name} clock {domain}.source"
                )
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
                map_value(
                    binding, f"IP manifest {name}.clock_constraints[{stringify(binding_index)}]"
                )
                domain = name_value(
                    binding.get("domain"),
                    f"IP manifest {name}.clock_constraints[{stringify(binding_index)}].domain",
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
                    fail_config(
                        f"IP manifest {name} clock constraint {domain}.virtual must be boolean"
                    )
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
                fail_config(
                    f"IP manifest {name} clock constraints do not cover all clock/reset domains"
                )
            physical_ports = [
                binding.get("port")
                for binding in [
                    binding for binding in clock_constraints if not binding.get("virtual")
                ]
            ]
            if len(unique(physical_ports)) != len(physical_ports):
                fail_config(f"IP manifest {name} clock constraints reuse a top-level port")

            def parse_top_binding(top, top_index):
                map_value(top, f"IP manifest {name}.top_bindings[{stringify(top_index)}]")
                top_name = name_value(
                    top.get("name"), f"IP manifest {name}.top_bindings[{stringify(top_index)}].name"
                )
                module_name = name_value(
                    top.get("module"), f"IP manifest {name} top {stringify(top_name)}.module"
                )
                testbench = name_value(
                    top.get("testbench"), f"IP manifest {name} top {stringify(top_name)}.testbench"
                )
                marker = stringify(top.get("pass_marker"))
                if not match_pattern(marker, re.compile("\\A[A-Z][A-Z0-9_]*\\Z")):
                    fail_config(
                        f"IP manifest {name} top {stringify(top_name)}.pass_marker is missing"
                    )
                return {
                    "name": top_name,
                    "module": module_name,
                    "testbench": testbench,
                    "pass_marker": marker,
                }

            top_bindings = [
                parse_top_binding(top, top_index)
                for (top, top_index) in enumerate_values(
                    array_value(
                        manifest.get("top_bindings", []), f"IP manifest {name}.top_bindings"
                    )
                )
            ]
            top_names = [top.get("name") for top in top_bindings]
            if len(unique(top_names)) != len(top_names):
                fail_config(f"IP manifest {name} has duplicate top bindings")
            local_profile_sources = unique(
                flat_map_values(
                    group.get("files")
                    for group in [
                        group for group in source_groups if group.get("root") == "workspace"
                    ]
                )
            )
            local_profile_dependencies = unique(
                flat_map_values(
                    group.get("dependencies")
                    for group in [
                        group for group in source_groups if group.get("root") == "workspace"
                    ]
                )
            )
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
                "kind": kind,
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
        interfaces = array_value(manifest.get("interfaces", []), f"IP manifest {name}.interfaces")
        for interface, interface_index in enumerate_values(interfaces):
            map_value(interface, f"IP manifest {name}.interfaces[{stringify(interface_index)}]")
            name_value(interface.get("name"), f"IP manifest {name}.interface.name")
            if not stringify(interface.get("protocol")):
                fail_config(f"IP manifest {name} interface protocol is missing")
            if not stringify(interface.get("direction")):
                fail_config(f"IP manifest {name} interface direction is missing")
        clocks = [
            stringify(element)
            for element in array_value(manifest.get("clocks", []), f"IP manifest {name}.clocks")
        ]
        resets = [
            stringify(element)
            for element in array_value(manifest.get("resets", []), f"IP manifest {name}.resets")
        ]

        def parse_include_dir(directory, directory_index):
            include_dir = relative_path(directory)
            if not os.path.isdir(os.path.join(repo_root, include_dir)):
                fail_config(
                    f"IP manifest {name} include_dirs[{stringify(directory_index)}] does not exist: {stringify(include_dir)}"
                )
            return include_dir

        include_dirs = [
            parse_include_dir(directory, directory_index)
            for (directory, directory_index) in enumerate_values(
                array_value(manifest.get("include_dirs", []), f"IP manifest {name}.include_dirs")
            )
        ]
        if len(unique(include_dirs)) != len(include_dirs):
            fail_config(f"IP manifest {name} include_dirs has duplicates")
        source_paths = [
            relative_path(source)
            for source in array_value(manifest.get("sources", []), f"IP manifest {name}.sources")
        ]
        filelist_dependencies = [
            relative_path(header)
            for header in array_value(manifest.get("headers", []), f"IP manifest {name}.headers")
        ]

        def parse_source_filelist(entry, filelist_index):
            map_value(entry, f"IP manifest {name}.source_filelists[{stringify(filelist_index)}]")
            filelist = relative_path(entry.get("filelist"))
            filelist_root = relative_path(entry.get("filelist_root", os.path.dirname(filelist)))
            (compile_sources, dependencies) = profile_filelist_sources(
                repo_root,
                filelist,
                filelist_root,
                f"IP manifest {name}.source_filelists[{stringify(filelist_index)}]",
            )
            filelist_dependencies.extend([filelist, *dependencies])
            return compile_sources

        source_filelists = [
            parse_source_filelist(entry, filelist_index)
            for (entry, filelist_index) in enumerate_values(
                array_value(
                    manifest.get("source_filelists", []), f"IP manifest {name}.source_filelists"
                )
            )
        ]
        source_paths = unique(source_paths + flatten(source_filelists))
        for source in source_paths:
            if not os.path.isfile(os.path.join(repo_root, source)):
                fail_config(f"IP manifest {name} source does not exist: {stringify(source)}")
        if kind == "master_implementation_provider":
            implementation = map_value(
                manifest.get("master_implementation"), f"IP manifest {name}.master_implementation"
            )
            compatible_masters = [
                name_value(
                    master, f"IP manifest {name}.master_implementation.compatible_masters entry"
                )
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
                        f"IP manifest {name}.master_implementation.defines.{mode}[{stringify(macro_index)}]",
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

            defines_by_mode = dict(
                parse_defines_by_mode(mode) for mode in ["simulation", "synthesis"]
            )
            dependencies_from_filelist = []

            def parse_source_group_2(group, group_index):
                map_value(
                    group,
                    f"IP manifest {name}.master_implementation.source_groups[{stringify(group_index)}]",
                )
                group_name = name_value(
                    group.get("name"),
                    f"IP manifest {name}.master_implementation.source_groups[{stringify(group_index)}].name",
                )
                compile = stringify(group.get("compile", "simulation"))
                if compile not in ["simulation", "synthesis", "both"]:
                    fail_config(
                        f"IP manifest {name} source group {stringify(group_name)} compile mode is invalid"
                    )

                def parse_file_2(source):
                    source_path = relative_path(source)
                    if not os.path.isfile(os.path.join(repo_root, source_path)):
                        fail_config(
                            f"IP manifest {name} source group {stringify(group_name)} source does not exist: {stringify(source_path)}"
                        )
                    return source_path

                files = [
                    parse_file_2(source)
                    for source in array_value(
                        group.get("files", []),
                        f"IP manifest {name}.master_implementation.source_groups[{stringify(group_index)}].files",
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
                parse_source_group_2(group, group_index)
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
            for module_name, field in items(
                {top_module: "top_module", wrapper_module: "wrapper_module"}
            ):
                pattern = re.compile(
                    f"\\bmodule\\s+(?:automatic\\s+)?{stringify(re.escape(module_name))}\\b"
                )
                count = sum(len(scan(text, pattern)) for text in list(module_text.values()))
                if count != 1:
                    fail_config(
                        f"IP manifest {name} {field} {module_name} must be defined exactly once, found {count}"
                    )
            configuration = core_configuration.validate(
                implementation.get("configuration"), root=repo_root
            )
            if has_value(configuration):
                dependencies.append(configuration["emitter"])
            master_implementation = {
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
            return {
                "path": path,
                "schema": schema,
                "name": name,
                "kind": kind,
                "interfaces": interfaces,
                "clocks": clocks,
                "resets": resets,
                "sources": [],
                "include_dirs": include_dirs,
                "profile_dependencies": [],
                "target_bindings": [],
                "provider_classes": [],
                "master_implementation": master_implementation,
            }

        def parse_target_binding_2(binding, binding_index):
            map_value(binding, f"IP manifest {name}.target_bindings[{stringify(binding_index)}]")
            target = name_value(
                binding.get("target"),
                f"IP manifest {name}.target_bindings[{stringify(binding_index)}].target",
            )
            protocol = stringify(binding.get("protocol"))
            width = integer(
                binding.get("data_width"),
                f"IP manifest {name}.target_bindings[{stringify(binding_index)}].data_width",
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
            parse_target_binding_2(binding, binding_index)
            for (binding, binding_index) in enumerate_values(
                array_value(
                    manifest.get("target_bindings", []), f"IP manifest {name}.target_bindings"
                )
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

        def parse_provider_class(provider, provider_index):
            map_value(provider, f"IP manifest {name}.provider_classes[{stringify(provider_index)}]")
            class_name = name_value(
                provider.get("name"),
                f"IP manifest {name}.provider_classes[{stringify(provider_index)}].name",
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
                integer(
                    width, f"IP manifest {name} provider class {stringify(class_name)}.data_widths"
                )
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
        return {
            "path": path,
            "schema": schema,
            "name": name,
            "kind": kind,
            "interfaces": interfaces,
            "clocks": clocks,
            "resets": resets,
            "sources": source_paths,
            "include_dirs": include_dirs,
            "profile_dependencies": unique(filelist_dependencies),
            "target_bindings": target_bindings,
            "provider_classes": provider_classes,
        }

    return [
        parse_manifest_path(manifest_path, index)
        for (manifest_path, index) in enumerate_values(manifests)
    ]
