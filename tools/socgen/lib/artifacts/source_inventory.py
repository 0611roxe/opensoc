import os

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    compact,
    file_hash,
    flat_map_values,
    freeze,
    inspect_value,
    split_text,
    stringify,
)


def build(
    *,
    root,
    software_paths,
    integration_sources,
    config_sources,
    ip_manifests,
    master_implementations,
    provider_modes,
    configuration_inputs,
    generator_components,
    reference_map=None,
    adapter_catalog=None,
    source_overrides=None,
    extra_sources=None,
):
    if extra_sources is None:
        extra_sources = []
    if source_overrides is None:
        source_overrides = {}
    try:
        paths = []
        append(paths, software_paths)
        append(paths, integration_sources)
        append(paths, config_sources)
        append(paths, [manifest["path"] for manifest in ip_manifests])
        append(paths, flat_map_values(manifest["sources"] for manifest in ip_manifests))
        append(
            paths,
            flat_map_values(manifest.get("profile_dependencies", []) for manifest in ip_manifests),
        )

        def build_implementation(implementation):
            return (
                flat_map_values(implementation["sources"][mode] for mode in provider_modes)
                + implementation["dependencies"]
            )

        append(
            paths,
            flat_map_values(
                build_implementation(implementation) for implementation in master_implementations
            ),
        )
        append(paths, compact([reference_map]))
        append(paths, compact([adapter_catalog]))
        append(paths, configuration_inputs)
        append(paths, generator_components)
        append(paths, extra_sources)

        def build_digest(path):
            source = source_overrides.get(path, os.path.join(root, path))
            if not os.path.isfile(source):
                reject_input(f"source does not exist: {path}")
            return [path, file_hash(source)]

        digests = dict(build_digest(path) for path in paths)
        return freeze({"paths": paths, "digests": digests})
    except KeyError as exception:
        return reject_input(f"source inventory is missing {stringify(exception.args[0])}")


def append(destination, values_):
    if not isinstance(values_, list):
        reject_input("source inventory group must be an array")
    for path in values_:
        if not valid_path_ok(path):
            reject_input(
                f"source inventory path must be repository-relative: {inspect_value(path)}"
            )
        if path not in destination:
            destination.append(path)
    return values_


def valid_path_ok(path):
    if not (isinstance(path, str) and bool(path) and (not path.startswith("/"))):
        return False
    return ".." not in split_text(path, "/")


def reject_input(message):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E701",
        context="generator source inventory",
        hint="declare repository-relative, existing sources through one versioned input contract",
    )
