from socgen.lib.support import (
    flat_map_values,
    group_by,
    has_value,
    items,
    lookup,
    sorted_entries,
    stringify,
    unique,
)


class Error(Exception):
    pass


MODPORTS = {
    "axi4": "AXI_BUS.Master",
    "ahb_lite": "OCN_AHB_LITE.Master",
    "apb3": "OCN_APB3.Master",
    "apb4": "APB.Master",
}


def emit(ir):
    try:
        name = ir["config"]
        bindings = bindings_by_target(ir)
        groups = group_by(bindings, key=lambda binding: binding["fabric_port"])
        validate_groups(groups)
        port_lines = target_port_lines(groups, ir["islands"])
        contract_name = f"{name}_target_port_contract.sv"
        shell_name = f"{name}_integration_shell.sv"
        return {
            contract_name: target_contract(name, len(bindings), len(groups), port_lines),
            shell_name: integration_shell(ir, len(bindings), port_lines),
            "contract_name": contract_name,
            "shell_name": shell_name,
            "port_names": list(groups.keys()),
        }
    except KeyError as error:
        raise Error(f"resolved IR missing {stringify(error.args[0])}")


def bindings_by_target(ir):
    all_ = flat_map_values(provider.get("target_bindings", []) for provider in ir["providers"])
    by_target = {binding["target"]: binding for binding in all_}
    return [
        entry
        for entry in (lookup(by_target, target["name"]) for target in ir["targets"])
        if entry is not None and entry is not False
    ]


def validate_groups(groups):
    for port, entries in items(groups):
        protocols = unique([entry["protocol"] for entry in entries])
        if len(protocols) != 1:
            raise Error(f"target fabric_port {port} mixes protocols")
        indices = [
            entry
            for entry in (entry.get("fabric_index") for entry in entries)
            if entry is not None and entry is not False
        ]
        if bool(indices) and sorted_entries(indices) != list(range(0, max(indices) + 1)):
            raise Error(f"target fabric_port {port} has sparse indices")
    return groups


def target_port_lines(groups, islands):
    island_by_target = {island["target"]: island for island in islands}

    def build_port(port, entries):
        modport = MODPORTS[lookup(entries, 0)["protocol"]]
        indices = [
            entry
            for entry in (entry.get("fabric_index") for entry in entries)
            if entry is not None and entry is not False
        ]
        island = lookup(
            [
                entry
                for entry in (lookup(island_by_target, entry["target"]) for entry in entries)
                if entry is not None and entry is not False
            ],
            0,
        )
        if has_value(island):
            width = len(island["peripherals"])
        elif not indices:
            width = 1
        else:
            width = max(indices) + 1
        if width == 1 and all(entry.get("fabric_index") is None for entry in entries):
            return f"    {stringify(modport)} {port}"
        return f"    {stringify(modport)} {port} [0:{stringify(width - 1)}]"

    return [build_port(port, entries) for (port, entries) in items(groups)]


def target_contract(name, slot_count, group_count, port_lines):
    return """// Generated typed target-slot boundary. Do not edit.
// Provider instances are intentionally outside this module.
module socgen_{}_target_port_contract(
{}
);
  localparam int unsigned SOCGEN_TARGET_PORT_GROUPS = {};
  localparam int unsigned SOCGEN_TARGET_PORT_SLOTS = {};
  initial begin
    if (SOCGEN_TARGET_PORT_SLOTS != {}) $fatal(1, "generated target port slot count mismatch");
    $display("SOCGEN_TARGET_PORT_CONTRACT_PASS groups=%0d slots=%0d", SOCGEN_TARGET_PORT_GROUPS, SOCGEN_TARGET_PORT_SLOTS);
  end
endmodule
""".format(
        stringify(name),
        stringify("    " if not port_lines else ",\n".join(map(stringify, port_lines))),
        stringify(group_count),
        stringify(slot_count),
        stringify(slot_count),
    )


def integration_shell(ir, slot_count, port_lines):
    name = ir["config"]
    clock_count = len(ir["clock_domains"])
    irq_count = len(ir["interrupts"])
    clock_width = max([clock_count, 1])
    irq_width = max([irq_count, 1])
    if ir["backend"] == "topology_only":
        irq_output = "irq_o"
    else:
        irq_output = "plic_source_o"
    ports = [
        f"    input logic [{stringify(clock_width - 1)}:0] clock_i",
        f"    input logic [{stringify(clock_width - 1)}:0] reset_ni",
        f"    input logic [{stringify(irq_width - 1)}:0] irq_i",
        f"    output logic [{stringify(irq_width - 1)}:0] {stringify(irq_output)}",
        f"    output logic [{stringify(clock_width - 1)}:0] provider_clock_o",
        f"    output logic [{stringify(clock_width - 1)}:0] provider_reset_ni_o",
        *port_lines,
    ]
    return """// Generated provider-adapter shell. Do not edit.
// This module is a typed handoff, not a third-party target implementation.
module socgen_{}_integration_shell(
{}
);
  localparam int unsigned SOCGEN_INTEGRATION_TARGET_SLOTS = {};
  localparam int unsigned SOCGEN_INTEGRATION_IRQ_SOURCES = {};
  localparam int unsigned SOCGEN_INTEGRATION_CLOCK_DOMAINS = {};
  assign {} = irq_i;
  assign provider_clock_o = clock_i;
  assign provider_reset_ni_o = reset_ni;
  initial begin
    if (SOCGEN_INTEGRATION_TARGET_SLOTS != {} ||
        SOCGEN_INTEGRATION_IRQ_SOURCES != {} ||
        SOCGEN_INTEGRATION_CLOCK_DOMAINS != {})
      $fatal(1, "generated integration shell count mismatch");
    $display("SOCGEN_INTEGRATION_SHELL_PASS targets=%0d irqs=%0d clocks=%0d",
             SOCGEN_INTEGRATION_TARGET_SLOTS, SOCGEN_INTEGRATION_IRQ_SOURCES,
             SOCGEN_INTEGRATION_CLOCK_DOMAINS);
  end
endmodule
""".format(
        stringify(name),
        stringify(",\n".join(map(stringify, ports))),
        stringify(slot_count),
        stringify(irq_count),
        stringify(clock_count),
        stringify(irq_output),
        stringify(slot_count),
        stringify(irq_count),
        stringify(clock_count),
    )
