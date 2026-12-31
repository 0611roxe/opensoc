import os
import re
from pathlib import Path

import socgen.lib.diagnostics as diagnostics
import socgen.lib.project.project_schema_validator as project_schema_validator
from socgen.lib.support import (
    absolute_path,
    difference,
    file_hash,
    freeze,
    items,
    lookup,
    match_pattern,
    read_yaml_text,
    realpath,
    sorted_entries,
    split_text,
    stringify,
    translate,
    unique,
)

TOP_KEYS = ["preset_schema", "kind", "name", "base", "overrides"]
OVERRIDE_KEYS = [
    "base_profile",
    "platform_profile",
    "system",
    "cpu",
    "clock_domains",
    "address_pools",
    "memories",
    "islands",
    "peripherals",
    "software",
    "simulation",
    "features",
]
NAMED_COLLECTIONS = ["clock_domains", "address_pools", "memories", "islands", "peripherals"]
RECORDS = ["system", "cpu", "software", "simulation", "features"]
ROOTS = ["soc/projects", "soc/presets"]
MAX_DEPTH = 8


def expand(path, *, root):
    try:
        absolute = absolute_path(path)
        repository = realpath(root)
        (project, sources, overlay_name) = expand_file(absolute, repository, [], 0)
        source_contract = [
            {"path": relative(source, repository), "sha256": file_hash(source)}
            for source in unique(sources)
        ]
        project["preset_provenance"] = {
            "schema": 1,
            "name": overlay_name,
            "overlay_sha256": file_hash(absolute),
            "sources": source_contract,
        }
        project_schema_validator.validate(project)
        return freeze(
            {
                "project": project,
                "sources": source_contract,
                "overlay_sha256": file_hash(absolute),
                "name": overlay_name,
            }
        )
    except OSError as exception:
        return reject_input(f"preset source cannot be read: {exception}")
    except ValueError as exception:
        return reject_input(
            f"preset YAML is invalid: {stringify(lookup(stringify(exception).splitlines(True), 0).strip())}"
        )


def expand_file(path, root, stack, depth):
    if depth > MAX_DEPTH:
        reject_input(f"preset overlay nesting exceeds {stringify(MAX_DEPTH)}")
    canonical = realpath(path)
    constrain_path(canonical, root)
    if canonical in stack:
        reject_input(
            f"preset overlay cycle: {stringify(' -> '.join(map(stringify, [relative(entry, root) for entry in stack + [canonical]])))}"
        )
    document = read_yaml_text(Path(canonical).read_text())
    if not (isinstance(document, dict) and document.get("kind") == "socgen_project_overlay"):
        validated = project_schema_validator.validate(document)
        if validated.get("schema") != 2:
            reject_input(
                f"preset base {stringify(relative(canonical, root))} must use project schema 2"
            )
        # Merge original address and IRQ declarations, not the normalized allocator records.
        return deep_copy(document), [canonical], None
    reject_unknown(document, TOP_KEYS, "preset")
    if type(document.get("preset_schema")) is not int or document["preset_schema"] != 1:
        reject_input("preset.preset_schema must be 1")
    if not match_pattern(stringify(document.get("name")), re.compile("\\A[a-z][a-z0-9_]*\\Z")):
        reject_input("preset.name must be a lowercase identifier")
    base = repository_path(document.get("base"), root, "preset.base")
    overrides = document.get("overrides", {})
    if not isinstance(overrides, dict):
        reject_input("preset.overrides must be a map")
    reject_unknown(overrides, OVERRIDE_KEYS, "preset.overrides")
    base_project, sources, _ = expand_file(base, root, stack + [canonical], depth + 1)
    project = apply(base_project, overrides)
    project["name"] = document["name"]
    return project, sources + [canonical], document["name"]


def apply(base, overrides):
    project = deep_copy(base)
    for section, value in items(overrides):
        if section in NAMED_COLLECTIONS:
            if not isinstance(value, dict):
                reject_input(f"preset.overrides.{stringify(section)} must be a map")
            destination = project.get(section, {})
            if not isinstance(destination, dict):
                reject_input(f"base project {stringify(section)} must be a map")
            for name, record in items(value):
                if not isinstance(record, dict):
                    reject_input(f"preset.overrides.{stringify(section)}.{name} must be a map")
                current = destination.get(stringify(name), {})
                if not isinstance(current, dict):
                    reject_input(f"base {stringify(section)}.{name} must be a map")
                destination[stringify(name)] = merge_record(current, record)
            project[section] = destination
        elif section in RECORDS:
            if not isinstance(value, dict):
                reject_input(f"preset.overrides.{stringify(section)} must be a map")
            current = project.get(section, {})
            if not isinstance(current, dict):
                reject_input(f"base project {stringify(section)} must be a map")
            project[section] = merge_record(current, value)
        else:
            project[section] = deep_copy(value)
    return project


def merge_record(base, override):
    result = deep_copy(base)
    for key, value in items(override):
        current = lookup(result, stringify(key))
        if isinstance(current, dict) and isinstance(value, dict):
            result[stringify(key)] = merge_record(current, value)
        else:
            result[stringify(key)] = deep_copy(value)
    return result


def repository_path(value, root, label):
    if not (
        isinstance(value, str)
        and value.endswith(".yaml")
        and (not value.startswith("/"))
        and (".." not in split_text(value, "/"))
    ):
        reject_input(f"{label} must be a repository-relative YAML path")
    return os.path.join(root, value)


def constrain_path(path, root):
    relative_path = relative(path, root)
    allowed = any(
        relative_path == prefix or relative_path.startswith(f"{stringify(prefix)}/")
        for prefix in ROOTS
    )
    if not (allowed and path.endswith(".yaml")):
        return reject_input(f"preset source is outside approved roots: {stringify(relative_path)}")


def relative(path, root):
    value = translate(stringify(os.path.relpath(Path(path), Path(root))), "\\", "/")
    if value == ".." or value.startswith("../"):
        reject_input(f"preset source escapes repository: {stringify(value)}")
    return value


def reject_unknown(value, allowed, label):
    if not isinstance(value, dict):
        reject_input(f"{label} must be a map")
    unknown = difference([stringify(element) for element in list(value.keys())], allowed)
    if unknown:
        return reject_input(
            f"{label} has unknown fields: {stringify(', '.join(map(stringify, sorted_entries(unknown))))}"
        )


def deep_copy(value):
    if isinstance(value, dict):
        return {stringify(key): deep_copy(child) for (key, child) in items(value)}
    if isinstance(value, list):
        return [deep_copy(child) for child in value]
    return value


def reject_input(message):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E423",
        context="preset overlay expansion",
        hint="use a schema-1 overlay, an approved base project and named instance overrides",
    )
