"""Resolve declared source roots, filelists and workspace dependencies."""

import os
import re
from pathlib import Path

from socgen.lib.compiler.config_values import (
    fail_config,
    relative_path,
)
from socgen.lib.support import (
    absolute_path,
    basename,
    enumerate_values,
    has_value,
    lookup,
    match_pattern,
    realpath,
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
