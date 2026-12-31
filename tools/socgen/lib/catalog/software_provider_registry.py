"""Validate software adapters and bind the selected driver once per project instance."""

from copy import deepcopy
from pathlib import Path
from typing import NoReturn

from socgen.lib.catalog import catalog_implementation
from socgen.lib.diagnostics import Error
from socgen.lib.support import read_yaml_file

ABI = 1
COMMON_HEADER = "software/socgen/include/socgen_driver.h"
SELFTEST_SOURCE = "software/socgen/src/socgen_selftest_main.c"
SELFTEST_SUPPORT_SOURCES = [
    SELFTEST_SOURCE,
    "software/socgen/src/socgen_probe.c",
    "software/socgen/src/socgen_register.c",
]
MANIFEST = "soc/software_providers.yaml"
_REGISTRY = Path(__file__).resolve().parents[4] / MANIFEST
PROVIDERS = read_yaml_file(_REGISTRY) if _REGISTRY.is_file() else {}


def fetch(name: str) -> dict:
    if name not in PROVIDERS:
        reject_input(f"software provider {name} has no registered driver adapter")
    return {**deepcopy(PROVIDERS[name]), "provider": name, "abi": ABI, "headers": [COMMON_HEADER]}


def resolve(instances: list[dict]) -> list[dict]:
    result = []
    for instance in sorted(instances, key=lambda item: item["name"]):
        provider = instance.get("software_adapter") or instance.get("providers", {}).get("software")
        if not provider:
            reject_input(f"instance {instance['name']} has no software provider")
        expected = fetch(provider)
        recorded = instance.get("software_binding")
        if recorded is not None and recorded != expected:
            reject_input(f"instance {instance['name']} software binding differs from registry")
        result.append({**instance, "software": expected})
    return result


def validate_catalog(entries: dict[str, dict]) -> None:
    used = {
        catalog_implementation.contract(entry)["software_adapter"] for entry in entries.values()
    }
    missing = sorted(used - PROVIDERS.keys())
    stale = [name for name in PROVIDERS if name not in used]
    if missing:
        reject_input(f"unregistered software providers: {','.join(missing)}")
    if stale:
        reject_input(f"software registry contains unused providers: {','.join(stale)}")
    ids = [provider["id"] for provider in PROVIDERS.values()]
    if any(type(value) is not int or value <= 0 for value in ids) or len(set(ids)) != len(ids):
        reject_input("software provider IDs must be unique and nonzero")


def reject_input(message: str) -> NoReturn:
    raise Error(
        message,
        code="SOCGEN-E428",
        context="software provider registry",
        hint="register a versioned driver and self-test adapter for every Catalog software provider",
    )
