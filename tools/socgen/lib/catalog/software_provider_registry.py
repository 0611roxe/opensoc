import copy
import os

import socgen.lib.catalog.catalog_implementation as catalog_implementation
import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    absolute_path,
    difference,
    dig,
    flat_map_values,
    has_value,
    lookup,
    read_yaml_file,
    sorted_entries,
    stringify,
    unique,
)

ABI = 1
COMMON_HEADER = "software/socgen/include/socgen_driver.h"
SELFTEST_SOURCE = "software/socgen/src/socgen_selftest_main.c"
SELFTEST_SUPPORT_SOURCES = [
    SELFTEST_SOURCE,
    "software/socgen/src/socgen_probe.c",
    "software/socgen/src/socgen_register.c",
]
MANIFEST = "soc/software_providers.yaml"
path = absolute_path(f"../../../../{stringify(MANIFEST)}", os.path.dirname(__file__))
if os.path.isfile(path):
    PROVIDERS = read_yaml_file(path)
else:
    PROVIDERS = {}


def fetch(name):
    provider = lookup(PROVIDERS, name)
    if not has_value(provider):
        reject_input(f"software provider {name} has no registered driver adapter")
    return deep_copy({**provider, **{"provider": name, "abi": ABI, "headers": [COMMON_HEADER]}})


def resolve(instances):

    def build_instance(instance):
        software_provider = instance.get("software_adapter") or dig(
            instance, "providers", "software"
        )
        if not has_value(software_provider):
            reject_input(f"instance {instance['name']} has no software provider")
        expected = fetch(software_provider)
        recorded = instance.get("software_binding")
        if recorded and recorded != expected:
            reject_input(f"instance {instance['name']} software binding differs from registry")
        return {**instance, **{"software": recorded or expected}}

    return [
        build_instance(instance)
        for instance in sorted_entries(instances, key=lambda instance: instance["name"])
    ]


def input_paths(instances, *, selftest=False):
    bindings = [instance["software"] for instance in resolve(instances)]
    paths = flat_map_values(binding["sources"] + binding["headers"] for binding in bindings)
    if has_value(selftest):
        paths.extend(SELFTEST_SUPPORT_SOURCES)
    return sorted(unique(paths))


def validate_catalog(entries):
    used = sorted(
        unique(
            [
                catalog_implementation.contract(entry)["software_adapter"]
                for entry in list(entries.values())
            ]
        )
    )
    missing = difference(used, list(PROVIDERS.keys()))
    stale = difference(list(PROVIDERS.keys()), used)
    if missing:
        reject_input(
            f"unregistered software providers: {stringify(','.join(map(stringify, missing)))}"
        )
    if stale:
        reject_input(
            f"software registry contains unused providers: {stringify(','.join(map(stringify, stale)))}"
        )
    ids = [provider["id"] for provider in list(PROVIDERS.values())]
    if not (len(unique(ids)) == len(ids) and all(element > 0 for element in ids)):
        reject_input("software provider IDs must be unique and nonzero")
    return True


def deep_copy(value):
    return copy.deepcopy(value)


def reject_input(message):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E428",
        context="software provider registry",
        hint="register a versioned driver and self-test adapter for every Catalog software provider",
    )
