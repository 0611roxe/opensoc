"""Resolve integration sources and check bindings against the selected topology."""

import os
from pathlib import Path

from socgen.lib.compiler.config_values import (
    fail_config,
    integer,
    stringify_keys,
)
from socgen.lib.compiler.manifest_sources import (
    profile_group_filelist,
    profile_realpath,
)
from socgen.lib.support import (
    file_hash,
    flat_map_values,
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


def select_integration_profiles(
    clock_domains, interrupt_data, ip_manifests, targets, *, root, resolve
):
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
    if resolve:
        resolved_integration_profiles = resolve_integration_profiles(root, integration_profiles)
    else:
        resolved_integration_profiles = []
    return integration_profiles, resolved_integration_profiles
