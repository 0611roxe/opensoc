"""Shared project testbench bindings for clocks, ports, memories and AXI activity."""

from socgen.lib.support import (
    chomp,
    difference,
    dig,
    flat_map_values,
    has_value,
    items,
    lookup,
    sorted_entries,
    stringify,
    unique,
)


class Error(Exception):
    pass


def validate_scalar_ports(ports):
    names = [port["name"] for port in ports]
    if len(unique(names)) != len(names):
        fail_emit("simulation scalar ports contain duplicates")
    for port in ports:
        if not (port["direction"] == "input" and port.get("required", False)):
            continue
        if not has_value(port.get("default_policy")):
            fail_emit(
                f"required simulation input {stringify(port.get('name'))} lacks default_policy"
            )
    return ports


def pin_connection_logic(contract):
    ports = {port["name"]: port for port in contract["external_ports"]}
    connections = contract.get("pin_connections", [])

    def build_line(connection):
        value = connection["from"]
        if "enable" in connection:
            enable = connection["enable"]
            if ports[enable]["width"] == 1:
                value = f"{stringify(enable)} ? {stringify(value)} : '0"
            else:
                value = f"{stringify(value)} & {stringify(enable)}"
        return f"  assign {stringify(connection['to'])} = {stringify(value)};"

    lines = [build_line(connection) for connection in connections]
    return [[connection["to"] for connection in connections], lines]


def scalar_port_logic(port, cpu, *, driven_inputs=None):
    if driven_inputs is None:
        driven_inputs = []
    name = port["name"]
    width = port["width"]
    if width == 1:
        range = ""
    else:
        range = f" [{stringify(width - 1)}:0]"
    if port["direction"] != "input":
        return [f"  logic{stringify(range)} {name};"]
    if name in driven_inputs:
        return [f"  logic{stringify(range)} {name};"]
    if port.get("default_policy", "idle_low") == "idle_low":
        return [f"  logic{stringify(range)} {name} = '0;"]
    if port.get("default_policy", "idle_low") == "idle_high":
        return [f"  logic{stringify(range)} {name} = '1;"]
    if port.get("default_policy", "idle_low") == "clock_100ns":
        return [f"  logic {name} = 1'b0;", f"  always #50 {name} = ~{name};"]
    if port.get("default_policy", "idle_low") == "reset_vector":
        return [
            f"  logic{stringify(range)} {name} = {width}'h{stringify('%x' % (cpu['reset_vector'],))};"
        ]
    return fail_emit(
        f"unsupported simulation default policy {stringify(port.get('default_policy'))}"
    )


def domain_connections(domains):
    return flat_map_values(
        [
            f".{stringify(domain['clock_port'])}({stringify(domain['clock_port'])})",
            f".{stringify(domain['reset_port'])}({stringify(domain['reset_port'])})",
        ]
        for (_name, domain) in items(ordered_domains(domains))
    )


def ordered_domains(domains):

    def make_ordered_domain(name, _domain):
        return [0 if name == "fabric" else 1, name]

    return sorted_entries(items(domains), key=lambda pair: make_ordered_domain(*pair))


def interrupt_widths(providers):
    outputs = flat_map_values(
        fragment["interrupt_outputs"] for fragment in list(providers.values())
    )

    def build_role(role):
        endpoint = next((output for output in outputs if output.get("cpu_role") == role), None)
        if not has_value(endpoint):
            fail_emit(f"simulation lacks {stringify(role)} interrupt endpoint")
        return [role, endpoint["width"]]

    return dict(build_role(role) for role in ["timer", "software", "external"])


def target_declarations(ir, target, boot_target):
    endpoint = target["endpoint"]
    bytes = endpoint["data_width"] // 8
    region = max(
        [entry for entry in ir["regions"] if entry["target"] == target["name"]],
        key=lambda entry: difference(entry["end"], entry["start"]),
        default=None,
    )
    words = max([difference(region["end"], region["start"]) // bytes, 1])
    name = target["name"]
    return [
        f"  AXI_BUS #(.AXI_ADDR_WIDTH(32), .AXI_DATA_WIDTH({endpoint['data_width']}), .AXI_ID_WIDTH({endpoint['id_width']}), .AXI_USER_WIDTH(1)) target_{name} ();",
        f"  int unsigned write_bursts_{name}, read_bursts_{name}, write_beats_{name}, read_beats_{name};",
        f"  localparam int unsigned MemoryWords_{name} = {stringify(words)};",
        f"  localparam bit IsBoot_{name} = 1'b1;"
        if name == boot_target
        else f"  localparam bit IsBoot_{name} = 1'b0;",
    ]


def memory_instance(_ir, resolution, target, boot_target, *, controls=False, random_controls=False):
    name = target["name"]
    if name == boot_target:
        init = "`SOCGEN_PROJECT_FIRMWARE_MEM"
    else:
        init = '""'
    domain = resolution["clock_domains"][dig(target, "endpoint", "clock_domain")]
    clock = domain["clock_port"]
    if domain["reset_active"] == "high":
        reset = f"~{stringify(domain['reset_port'])}"
    else:
        reset = domain["reset_port"]
    if has_value(controls):
        error_enable = "memory_error_enable"
    else:
        error_enable = "1'b0"
    if has_value(controls):
        error_address = "memory_error_address"
    else:
        error_address = "'0"
    if has_value(controls):
        error_mask = "memory_error_mask"
    else:
        error_mask = "'0"
    if has_value(random_controls):
        random_enable = "memory_random_wait_enable"
    else:
        random_enable = "1'b0"
    if has_value(random_controls):
        random_seed = "memory_random_wait_seed"
    else:
        random_seed = "'0"
    if has_value(random_controls):
        random_mode = "memory_random_wait_mode"
    else:
        random_mode = "'0"
    return chomp(
        f"""socgen_tb_memory #(
  .MemWords(MemoryWords_{name}), .InitFile({stringify(init)})
) i_memory_{name} (
  .clk_i({clock}), .rst_ni({stringify(reset)}), .axi(target_{name}),
  .write_burst_count_o(write_bursts_{name}), .read_burst_count_o(read_bursts_{name}),
  .write_beat_count_o(write_beats_{name}), .read_beat_count_o(read_beats_{name}),
  .error_enable_i({stringify(error_enable)}), .error_address_i({stringify(error_address)}), .error_address_mask_i({stringify(error_mask)}),
  .random_wait_enable_i({stringify(random_enable)}), .random_wait_seed_i({stringify(random_seed)}), .random_wait_mode_i({stringify(random_mode)})
);
"""
    )


def clock_reset_logic(simulation_contract):
    clocks = simulation_contract["clocks"]
    resets = simulation_contract["resets"]
    release_cycles = unique([reset["release_after_reference_cycles"] for reset in resets])
    if len(release_cycles) != 1:
        fail_emit("all resets must currently share one release cycle")
    reference_domain = dig(simulation_contract, "run", "reference_clock_domain")
    reference_clock = next((clock for clock in clocks if clock["domain"] == reference_domain), None)
    if not has_value(reference_clock):
        fail_emit(f"reference clock domain {stringify(reference_domain)} is absent")

    def build_line_2(clock, index):
        domain = clock["domain"]
        port = clock["port"]
        return [
            f"  logic {port};",
            f"  socgen_tb_clock #(.ClockIndex({index}), .PeriodNs({stringify(clock['period_ns'])}), .PhaseNs({stringify(clock['phase_ns'])})) i_clock_{domain} (.clk_o({port}));",
        ]

    lines = flat_map_values(build_line_2(clock, index) for index, clock in enumerate(clocks))
    active_high_mask = sum(
        1 << index if reset["active"] == "high" else 0 for index, reset in enumerate(resets)
    )
    lines.append(f"  logic [{stringify(len(resets) - 1)}:0] socgen_reset_bus;")
    lines.append("  logic socgen_runtime_reset_requested;")
    lines.append("  logic socgen_runtime_reset_active;")
    lines.append("  logic socgen_runtime_reset_done;")
    lines.append("  logic [5:1] socgen_runtime_reset_triggers;")
    for index, reset in enumerate(resets):
        lines.append(f"  logic {stringify(reset['port'])};")
        lines.append(f"  assign {stringify(reset['port'])} = socgen_reset_bus[{index}];")
    lines.append(
        f"  socgen_tb_reset_sequencer #(.NumResets({len(resets)}), .ReleaseCycles({stringify(lookup(release_cycles, 0))}), .ActiveHighMask({len(resets)}'h{active_high_mask:x})) i_reset_sequencer (.ref_clk_i({stringify(reference_clock['port'])}), .runtime_reset_triggers_i(socgen_runtime_reset_triggers), .reset_o(socgen_reset_bus), .runtime_reset_requested_o(socgen_runtime_reset_requested), .runtime_reset_active_o(socgen_runtime_reset_active), .runtime_reset_done_o(socgen_runtime_reset_done));"
    )
    deasserted = " && ".join(
        map(
            stringify,
            [
                f"!{stringify(reset['port'])}" if reset["active"] == "high" else reset["port"]
                for reset in resets
            ],
        )
    )
    return [lines, deasserted]


def fail_emit(message):
    raise Error(message)


def memory_targets(ir, contract):
    targets = {target["name"]: target for target in ir["targets"]}
    result = []
    for memory in contract["memories"]:
        name = memory["target"]
        if name not in targets:
            fail_emit(f"simulation memory target {name} is absent from resolved IR")
        target = targets[name]
        if dig(target, "endpoint", "protocol") != "axi4":
            fail_emit(f"simulation memory target {name} must use AXI4")
        result.append(target)
    return result


def traffic_counters(targets):
    return [
        f"{counter}_{target['name']}"
        for target in targets
        for counter in ("write_bursts", "read_bursts", "write_beats", "read_beats")
    ]


def outstanding_traffic(targets, *, external_master=False):
    buses = ["master_core"] if external_master else []
    buses.extend(f"target_{target['name']}" for target in targets)
    return " || ".join(
        f"{bus}.{channel}_valid" for bus in buses for channel in ("aw", "w", "b", "ar", "r")
    )
