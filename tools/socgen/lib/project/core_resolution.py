import copy

import socgen.lib.diagnostics as diagnostics
from socgen.lib.support import (
    difference,
    dig,
    freeze,
    has_value,
    items,
    lookup,
    sorted_entries,
    stringify,
    subset,
    unique,
)


def resolve(*, project, system, catalog):
    try:
        if project["schema"] == 2:
            provider = dig(project, "cpu", "provider")
        else:
            provider = system.get("core")
        if not has_value(provider):
            return None
        entry = lookup(catalog["entries"], provider)
        if not has_value(entry):
            reject_input(f"unknown core provider {stringify(provider)}")
        if project["schema"] == 2:
            cpu = project["cpu"]
        else:
            cpu = None
        if cpu and cpu["type"] != entry["architecture"]:
            reject_input(
                f"CPU architecture {stringify(cpu.get('type'))} mismatches provider {stringify(provider)}"
            )
        endpoint = entry["endpoint"]
        checks = {
            "protocol": ["axi4", endpoint["protocol"]],
            "data width": [system["fabric_data_width"], endpoint["data_widths"]],
            "address width": [system["address_width"], endpoint["address_widths"]],
            "ID width": [system["fabric_id_width"], endpoint["id_widths"]],
        }
        for label, (requested, supported) in items(checks):
            if isinstance(supported, list):
                valid = requested in supported
            else:
                valid = supported == requested
            if not has_value(valid):
                reject_input(
                    f"core provider {stringify(provider)} does not support {label} {stringify(requested)}"
                )
        parameters = resolve_parameters(
            provider,
            entry["parameters"],
            (cpu.get("parameters", {}) if cpu is not None else None) or {},
        )
        if has_value(cpu):
            validate_cpu(project, cpu, provider, entry, parameters)
        required_roles = [interrupt["role"] for interrupt in entry["interrupt_inputs"]]
        if not (
            sorted_entries(required_roles) == sorted(["cpu_software", "cpu_timer", "plic_target"])
            or not required_roles
        ):
            reject_input(
                f"core provider {stringify(provider)} has an incomplete CPU interrupt contract"
            )
        provider_modes = [
            mode for mode in ["simulation", "synthesis"] if mode in entry["providers"]
        ]
        manifests = unique([entry["providers"][mode] for mode in provider_modes])
        return freeze(
            {
                "name": "core",
                "type": entry["architecture"],
                "provider": provider,
                "binding": deep_copy(entry["binding"]),
                "endpoint": deep_copy(endpoint),
                "reset_vector": deep_copy(entry["reset_vector"]),
                "software_profiles": deep_copy(entry["software_profiles"]),
                "interrupt_inputs": deep_copy(entry["interrupt_inputs"]),
                "error_response": entry["error_response"],
                "parameters": parameters,
                "provider_modes": provider_modes,
                "manifests": manifests,
            }
        )
    except KeyError as exception:
        return reject_input(f"core resolution input is missing {stringify(exception.args[0])}")


def resolve_parameters(provider, contracts, supplied):
    unknown = difference(list(supplied.keys()), list(contracts.keys()))
    if unknown:
        reject_input(
            f"core provider {stringify(provider)} has unknown parameters: {stringify(','.join(map(stringify, unknown)))}"
        )

    def make_resolve_parameter(name, contract):
        value = supplied.get(name, contract["default"])
        if (
            name in supplied
            and (not has_value(contract["user_visible"]))
            and (value != contract["default"])
        ):
            reject_input(f"core provider {stringify(provider)}.{name} is not user configurable")
        if contract["type"] == "integer":
            valid = type(value) is int and contract["min"] <= value <= contract["max"]
        elif contract["type"] == "enum":
            valid = value in contract["values"]
        else:
            valid = False
        if not has_value(valid):
            reject_input(f"core provider {stringify(provider)}.{name} is invalid")
        return [name, value]

    return dict(make_resolve_parameter(name, contract) for (name, contract) in items(contracts))


def validate_cpu(project, cpu, provider, entry, parameters):
    reset_vector = cpu["reset_vector"]
    reset_contract = entry["reset_vector"]
    if not (
        reset_contract["minimum"] <= reset_vector <= reset_contract["maximum"]
        and reset_vector % reset_contract["alignment"] == reset_contract.get("offset", 0)
    ):
        reject_input(
            f"CPU reset vector 0x{stringify('%x' % (reset_vector,))} violates core provider {stringify(provider)}"
        )
    xlen = dig(project, "software", "xlen")
    if parameters["xlen"] != xlen:
        reject_input(
            f"software XLEN {stringify(xlen)} mismatches core provider {stringify(provider)}"
        )
    if dig(project, "software", "march").startswith("rv64"):
        march_xlen = 64
    else:
        march_xlen = 32
    if march_xlen != xlen:
        reject_input("software MARCH and XLEN disagree")
    software_profile = subset(project["software"], "xlen", "march", "mabi")
    if not any(
        subset(profile, "xlen", "march", "mabi") == software_profile
        for profile in entry["software_profiles"]
    ):
        return reject_input(f"software ABI is unsupported by core provider {stringify(provider)}")


def deep_copy(value):
    return copy.deepcopy(value)


def reject_input(message, code="SOCGEN-E426"):
    raise diagnostics.Error(
        message,
        code=code,
        context="Core Catalog resolution",
        hint="select a compatible Core provider, fabric width, reset vector and software ABI",
    )
