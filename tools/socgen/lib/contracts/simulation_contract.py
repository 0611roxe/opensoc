import copy

import socgen.lib.contracts.simulation_contract_validator as simulation_contract_validator
from socgen.lib.support import (
    difference,
    dig,
    flat_map_values,
    has_value,
    items,
    lookup,
    sorted_entries,
    stringify,
)


class Error(Exception):
    pass


SCHEMA = 2


def build(ir, fragment_contracts=None):
    try:
        resolution = dig(ir, "source_contract", "project_resolution") or {}
        if resolution.get("project_schema") != 2:
            fail_contract("simulation contract requires project schema 2")
        fragments = fragment_contracts or resolution.get("fragment_contracts")
        if not isinstance(fragments, dict):
            fail_contract("simulation contract requires resolved fragment contracts")
        graph = fragments["graph"]
        providers = fragments["providers"]
        simulation = resolution["simulation_contract"]
        domains = resolution["clock_domains"]
        if external_master_ok(fragments["master"]):
            run_mode = "external_axi"
        else:
            run_mode = "firmware_boot"
        external_ports = sorted(
            [port for port in graph["external_ports"] if port.get("kind") != "bus"],
            key=lambda port: port["name"],
        )
        memory_targets = external_memory_targets(ir, resolution, providers)
        boot_target = target_for_address(ir, resolution["software_contract"]["image_base"])
        mailbox = mailbox_observer(ir, resolution)
        primary_uart = dig(resolution, "system_roles", "console_uart", "primary")
        if not has_value(primary_uart):
            fail_contract("simulation contract lacks a primary console UART")
        console_port = next(
            (
                port
                for port in external_ports
                if port["direction"] == "output" and primary_uart in port.get("owners", [])
            ),
            None,
        )
        if not has_value(console_port):
            fail_contract(f"primary console {stringify(primary_uart)} lacks an output port")
        contract = {
            "schema": SCHEMA,
            "config": ir["config"],
            "project_schema": 2,
            "design": {
                "top_module": f"socgen_{ir['config']}_design_top",
                "simulation_top_module": f"socgen_{ir['config']}_sim_top",
                "simulation_file": f"generated/{ir['config']}_tb_bindings.sv",
                "filelists": {"design": "design.f", "verilator": "verilator.f", "xsim": "vivado.f"},
            },
            "firmware": {
                "build_contract": "generated/build_contract.yaml",
                "memory_define": "SOCGEN_PROJECT_FIRMWARE_MEM",
                "boot_target": boot_target,
                "image_base": resolution["software_contract"]["image_base"],
            },
            "clocks": clock_contract(domains, simulation),
            "resets": reset_contract(domains, simulation),
            "external_ports": deep_copy(external_ports),
            "pin_connections": deep_copy(simulation.get("pin_connections", [])),
            "memories": [
                memory_contract(ir, resolution, target, boot_target, mailbox["target"])
                for target in memory_targets
            ],
            "master_expectations": master_expectations(ir, simulation),
            "observers": {
                "console": {"instance": primary_uart, "tx_port": console_port["name"]},
                "interrupts": interrupt_observers(graph),
                "mailbox": mailbox,
                "drain_targets": sorted([target["name"] for target in memory_targets]),
            },
            "run": {
                "mode": run_mode,
                "error_response": dig(resolution, "master_instance", "error_response"),
                "default_simulator": simulation["default_simulator"],
                "seed": simulation["seed"],
                "timeout_cycles": simulation["timeout_cycles"],
                "reference_clock_domain": "fabric",
                "require_special_activity": any(
                    name != "core" and expectation.get("required", False)
                    for (name, expectation) in items(simulation.get("master_expectations", {}))
                ),
            },
            "result": {
                "pass_marker": "SOCGEN_EXTERNAL_AXI_PASS"
                if run_mode == "external_axi"
                else "SOCGEN_PROJECT_BOOT_PASS",
                "fail_marker": "SOCGEN_EXTERNAL_AXI_FAIL"
                if run_mode == "external_axi"
                else "SOCGEN_PROJECT_BOOT_FAIL",
                "pass_value": mailbox["pass_value"],
                "fail_value": mailbox["fail_value"],
            },
        }
        return simulation_contract_validator.validate(contract, ir=ir)
    except KeyError as error:
        return fail_contract(f"simulation contract is missing {stringify(error.args[0])}")
    except simulation_contract_validator.Error as error:
        return fail_contract(stringify(error))


def external_master_ok(fragment):
    return isinstance(fragment, dict) and any(
        endpoint.get("direction") == "external_initiator"
        for endpoint in fragment.get("bus_endpoints", [])
    )


def clock_contract(domains, simulation):
    return [
        {
            "domain": name,
            "port": domain["clock_port"],
            "period_ns": simulation["clock_periods_ns"][name],
            "phase_ns": simulation["clock_phases_ns"][name],
        }
        for (name, domain) in items(ordered_domains(domains))
    ]


def reset_contract(domains, simulation):
    return [
        {
            "domain": name,
            "port": domain["reset_port"],
            "active": domain["reset_active"],
            "release_after_reference_cycles": simulation["reset_cycles"],
        }
        for (name, domain) in items(ordered_domains(domains))
    ]


def ordered_domains(domains):

    def make_ordered_domain(name, _domain):
        return [0 if name == "fabric" else 1, name]

    return sorted_entries(items(domains), key=lambda pair: make_ordered_domain(*pair))


def external_memory_targets(ir, resolution, providers):
    bound = [instance["target"] for instance in resolution["instances"]]
    explicit = [
        entry
        for entry in (
            port["name"].removeprefix("target_") if port.get("kind") == "bus" else None
            for port in flat_map_values(
                fragment["external_ports"] for fragment in list(providers.values())
            )
        )
        if entry is not None and entry is not False
    ]
    targets = [
        target
        for target in ir["targets"]
        if target["name"] not in bound or target["name"] in explicit
    ]
    if not targets:
        fail_contract("simulation contract requires at least one external memory target")
    return sorted_entries(targets, key=lambda target: target["index"])


def target_for_address(ir, address):
    regions = [
        region for region in ir["regions"] if address >= region["start"] and address < region["end"]
    ]
    if len(regions) != 1:
        fail_contract(
            "software image address 0x%08x does not resolve to exactly one region" % (address,)
        )
    return lookup(regions, 0)["target"]


def memory_contract(ir, resolution, target, boot_target, mailbox_target):
    endpoint = target["endpoint"]
    regions = [region for region in ir["regions"] if region["target"] == target["name"]]
    if not regions:
        fail_contract(f"external memory target {stringify(target.get('name'))} has no region")
    size = max([difference(region["end"], region["start"]) for region in regions])
    if target["name"] == boot_target:
        role = "boot"
    elif target["name"] == mailbox_target:
        role = "data"
    else:
        role = "auxiliary"
    domain_name = endpoint["clock_domain"]
    if domain_name not in resolution["clock_domains"]:
        fail_contract(
            f"external memory target {stringify(target.get('name'))} uses unknown domain {stringify(domain_name)}"
        )
    variant = memory_variant(resolution, target, role)
    return {
        "target": target["name"],
        "role": role,
        "size": size,
        "clock_domain": domain_name,
        "protocol": endpoint["protocol"],
        "address_width": endpoint.get("address_width", dig(ir, "fabric", "address_width")),
        "data_width": endpoint["data_width"],
        "id_width": endpoint["id_width"],
        "init": "firmware" if role == "boot" else "zero",
        "provider_variant": variant,
    }


def memory_variant(resolution, target, role):
    memories = resolution["memories"]
    if role == "boot":
        matches = [entry for entry in list(memories.values()) if entry["role"] == "boot"]
        if len(matches) != 1:
            fail_contract("simulation contract requires exactly one resolved boot memory")
        memory = lookup(matches, 0)
    else:
        instance = next(
            (
                entry
                for entry in resolution["instances"]
                if entry["type"] == "axi_sram" and entry["target"] == target["name"]
            ),
            None,
        )
        memory = instance and lookup(memories, instance["name"])
    if not has_value(memory):
        fail_contract(
            f"simulation memory target {stringify(target.get('name'))} has no provider variant"
        )
    return memory["provider_variant"]


def interrupt_observers(graph):
    by_role = {
        entry["cpu_role"]: {
            "signal": entry["signal"],
            "endpoint": entry["endpoint"],
            "signal_kind": entry["signal_kind"],
            "sources": entry.get("sources", []),
        }
        for entry in [entry for entry in graph["interrupt_connections"] if entry.get("cpu_role")]
    }
    for role in ["software", "timer", "external"]:
        if role not in by_role:
            fail_contract(f"simulation contract lacks {stringify(role)} interrupt observer")
    return {role: by_role[role] for role in sorted(by_role)}


def master_expectations(ir, simulation):
    configured = simulation.get("master_expectations", {})
    known = [master["name"] for master in ir["masters"]]
    unknown = difference(list(configured.keys()), known)
    if unknown:
        fail_contract(
            f"simulation expectations reference unknown master {stringify(lookup(unknown, 0))}"
        )

    def build_master(master):
        name = master["name"]
        expectation = configured.get(name, {})
        return {
            "name": name,
            "index": master["index"],
            "required": expectation.get("required", False),
            "min_accepted": expectation.get("min_accepted", 0),
            "min_completed": expectation.get("min_completed", 0),
            "max_response_errors": expectation.get("max_response_errors", 0),
            "max_decerr": expectation.get("max_decerr", 0),
        }

    return [
        build_master(master)
        for master in sorted_entries(ir["masters"], key=lambda master: master["index"])
    ]


def mailbox_region(ir: dict, mailbox: dict) -> dict:
    """Use the named data memory for both the firmware address and the simulation monitor."""
    name = mailbox["memory"]
    region = next((item for item in ir["regions"] if item["name"] == name), None)
    if region is None:
        fail_contract(f"mailbox memory {name} has no resolved region")
    if mailbox.get("target", region["target"]) != region["target"]:
        fail_contract(f"mailbox memory {name} does not map to target {mailbox['target']}")
    if not 0 <= mailbox["offset"] <= region["end"] - region["start"] - 4:
        fail_contract(f"mailbox word is outside memory {name}")
    return region


def mailbox_observer(ir: dict, resolution: dict) -> dict:
    contract = resolution["software_contract"]["pass_mailbox"]
    region = mailbox_region(ir, contract)
    return {
        "memory": contract["memory"],
        "target": region["target"],
        "offset": contract["offset"],
        "stage_offset": contract["offset"] - 4,
        "expected_offset": contract["offset"] - 8,
        "got_offset": contract["offset"] - 12,
        "pass_value": contract["value"],
        "fail_value": contract["fail_value"],
    }


def deep_copy(value):
    return copy.deepcopy(value)


def fail_contract(message):
    raise Error(message)
