"""Inputs shared by project validation, resource allocation and fabric construction."""

from copy import deepcopy
from dataclasses import dataclass
from pathlib import Path

from socgen.lib.compiler.config_loader import ConfigDocument
from socgen.lib.diagnostics import Error


@dataclass(frozen=True)
class ProjectInputs:
    root: Path
    path: Path
    source: dict
    canonical: dict
    project: dict
    base: ConfigDocument
    catalog: dict
    platform: dict
    bundles: dict
    previous: dict
    enabled: dict[str, dict]
    core: dict | None

    @property
    def entries(self) -> dict[str, dict]:
        return self.catalog["entries"]

    @property
    def system(self) -> dict:
        return self.project["system"]


def resolver_view(project: dict) -> dict:
    """Expose non-boot memories as AXI targets while retaining the original CPU contract."""
    try:
        if project["schema"] != 2:
            reject_input(f"resolver requires canonical schema 2, got {project.get('schema')}")
        peripherals = deepcopy(project["peripherals"])
        for name, memory in project["memories"].items():
            if memory["role"] == "boot":
                continue
            if name in peripherals:
                reject_input(f"memory {name} conflicts with peripheral {name}")
            peripherals[name] = {
                "type": memory["type"],
                "enabled": True,
                "address": deepcopy(memory["address"]),
                "irq": {"mode": "none"},
                "access": deepcopy(memory["access"]),
                "size": memory["size"],
                "clock_domain": memory["clock_domain"],
                "protocol": "axi4",
                "cacheable": memory.get("cacheable", True),
                "provider_variant": memory["provider_variant"],
                "parameters": deepcopy(memory["parameters"]),
            }
        return {
            "schema": 1,
            "name": project["name"],
            "base_profile": project["base_profile"],
            "system": {
                **deepcopy(project["system"]),
                "core": project["cpu"]["provider"],
                "provider_profile": "registered",
                "provider_backend": "instance_adapters",
            },
            "cpu": deepcopy(project["cpu"]),
            "address_pools": deepcopy(project["address_pools"]),
            "islands": deepcopy(project["islands"]),
            "peripherals": peripherals,
        }
    except KeyError as error:
        reject_input(f"project model is missing {error.args[0]}")


def reject_input(message: str):
    raise Error(
        message,
        code="SOCGEN-E423",
        context="project model",
        hint="use the current project contract",
    )
