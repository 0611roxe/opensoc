import copy

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import dig, items, stringify


def resolver_view(project):
    try:
        if project["schema"] != 2:
            reject_input(
                f"resolver requires canonical schema 2, got {stringify(project.get('schema'))}"
            )
        peripherals = deep_copy(project["peripherals"])
        for name, memory in items(project["memories"]):
            if memory["role"] == "boot":
                continue
            if name in peripherals:
                reject_input(f"memory {name} conflicts with peripheral {name}")
            peripherals[name] = {
                "type": memory["type"],
                "enabled": True,
                "address": deep_copy(memory["address"]),
                "irq": {"mode": "none"},
                "access": deep_copy(memory["access"]),
                "size": memory["size"],
                "clock_domain": memory["clock_domain"],
                "protocol": "axi4",
                "cacheable": memory.get("cacheable", True),
                "provider_variant": memory["provider_variant"],
                "parameters": deep_copy(memory["parameters"]),
            }
        system = {
            **deep_copy(project["system"]),
            **{
                "core": dig(project, "cpu", "provider"),
                "provider_profile": "registered",
                "provider_backend": "instance_adapters",
            },
        }
        return {
            "schema": 1,
            "name": project["name"],
            "base_profile": project["base_profile"],
            "system": system,
            "address_pools": deep_copy(project["address_pools"]),
            "islands": deep_copy(project["islands"]),
            "peripherals": peripherals,
        }
    except KeyError as error:
        return reject_input(f"project model is missing {stringify(error.args[0])}")


def deep_copy(value):
    return copy.deepcopy(value)


def reject_input(message):
    raise diagnostics.Error(
        message,
        code="SOCGEN-E423",
        context="project model",
        hint="use the current project contract",
    )
