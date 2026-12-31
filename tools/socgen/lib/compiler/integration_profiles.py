"""Resolve the files, roots and compile options of selected integration profiles."""

import os
from pathlib import Path

from socgen.lib.compiler.config_values import (
    fail_config,
    stringify_keys,
)
from socgen.lib.compiler.manifest_sources import (
    profile_group_filelist,
    profile_realpath,
)
from socgen.lib.support import (
    file_hash,
    has_value,
    lookup,
    realpath,
    stringify,
    unique,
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
