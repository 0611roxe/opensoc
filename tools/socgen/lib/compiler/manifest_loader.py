"""Load IP inputs in declaration order and dispatch validation by manifest kind."""

import os
from pathlib import Path

from socgen.lib.compiler.config_values import (
    array_value,
    fail_config,
    integer,
    map_value,
    name_value,
    relative_path,
)
from socgen.lib.compiler.manifest_sources import profile_filelist_sources
from socgen.lib.compiler.master_manifest import parse_master
from socgen.lib.compiler.profile_manifest import parse_profile
from socgen.lib.compiler.target_manifest import provider_classes, target_bindings
from socgen.lib.support import (
    enumerate_values,
    flatten,
    read_yaml_text,
    stringify,
    unique,
)


def _rtl_sources(repo_root, name, manifest):
    interfaces = array_value(manifest.get("interfaces", []), f"IP manifest {name}.interfaces")
    for interface, interface_index in enumerate_values(interfaces):
        map_value(interface, f"IP manifest {name}.interfaces[{interface_index}]")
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
                f"IP manifest {name} include_dirs[{directory_index}] does not exist: {stringify(include_dir)}"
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
        map_value(entry, f"IP manifest {name}.source_filelists[{filelist_index}]")
        filelist = relative_path(entry.get("filelist"))
        filelist_root = relative_path(entry.get("filelist_root", os.path.dirname(filelist)))
        (compile_sources, dependencies) = profile_filelist_sources(
            repo_root,
            filelist,
            filelist_root,
            f"IP manifest {name}.source_filelists[{filelist_index}]",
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
    return interfaces, clocks, resets, include_dirs, source_paths, filelist_dependencies


def _load_one(repo_root, manifest_path, index, names):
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
    names.add(name)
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
        return parse_profile(repo_root, path, name, manifest, schema)
    interfaces, clocks, resets, include_dirs, source_paths, dependencies = _rtl_sources(
        repo_root, name, manifest
    )
    result = {
        "path": path,
        "schema": schema,
        "name": name,
        "kind": kind,
        "interfaces": interfaces,
        "clocks": clocks,
        "resets": resets,
        "sources": source_paths,
        "include_dirs": include_dirs,
        "profile_dependencies": unique(dependencies),
        "target_bindings": [],
        "provider_classes": [],
    }
    if kind == "master_implementation_provider":
        result.update(
            sources=[],
            profile_dependencies=[],
            master_implementation=parse_master(repo_root, path, name, manifest),
        )
    else:
        result["target_bindings"] = target_bindings(repo_root, name, manifest, source_paths)
        result["provider_classes"] = provider_classes(repo_root, name, manifest, source_paths)
    return result


def load_ip_manifests(repo_root, paths):
    """Preserve manifest order and reject duplicate names across all kinds."""
    names = set()
    return [
        _load_one(repo_root, path, i, names)
        for i, path in enumerate(array_value(paths, "ip_manifests"))
    ]
