import os
import re
from pathlib import Path

import socgen.lib.contracts.simulation_contract as simulation_contract_module
from socgen.lib.support import (
    absolute_path,
    chomp,
    difference,
    dig,
    enumerate_values,
    flat_map_values,
    has_value,
    intersection,
    items,
    lookup,
    match_pattern,
    number_text,
    reverse,
    sorted_entries,
    stringify,
    unique,
)


class Error(Exception):
    pass


MASTER_SCOREBOARD = absolute_path(
    "../../../../sim/tb/socgen/socgen_tb_master_scoreboard.sv", os.path.dirname(__file__)
)
CLOCK_RESET = absolute_path(
    "../../../../sim/tb/socgen/socgen_tb_clock_reset.sv", os.path.dirname(__file__)
)
MEMORY = absolute_path("../../../../sim/tb/socgen/socgen_tb_memory.sv", os.path.dirname(__file__))
AXI_MONITOR = absolute_path(
    "../../../../sim/tb/socgen/socgen_tb_axi_monitor.sv", os.path.dirname(__file__)
)
FINISH_CHECKER = absolute_path(
    "../../../../sim/tb/socgen/socgen_tb_finish_checker.sv", os.path.dirname(__file__)
)
SHARED_SOURCES = [CLOCK_RESET, MASTER_SCOREBOARD, MEMORY, AXI_MONITOR, FINISH_CHECKER]


def emit(ir, fragment_contracts):
    try:
        resolution = dig(ir, "source_contract", "project_resolution") or {}
        if resolution.get("project_schema") != 2:
            return {"files": {}, "simulation_names": []}
        if not has_value(fragment_contracts.get("master")):
            fail_emit("schema-2 simulation requires a bound master fragment")
        name = ir["config"]
        config_name = f"{name}_tb_config_pkg.sv"
        file_name = f"{name}_tb_bindings.sv"
        module_name = f"socgen_{name}_sim_top"
        simulation_contract = simulation_contract_module.build(ir, fragment_contracts)
        package_module = f"socgen_{name}_tb_config_pkg"
        contents = render(
            ir, resolution, fragment_contracts, module_name, simulation_contract, package_module
        )
        files = {
            config_name: render_config_package(ir, simulation_contract, package_module),
            file_name: contents,
        }
        simulation_names = [config_name, file_name]
        simulation_sources = [repository_source(path) for path in SHARED_SOURCES]
        return {
            "files": files,
            "simulation_names": simulation_names,
            "simulation_sources": simulation_sources,
            "smoke_name": file_name,
            "module_name": module_name,
        }
    except KeyError as error:
        return fail_emit(f"simulation contract is missing {stringify(error.args[0])}")


def render(ir, resolution, contracts, module_name, simulation_contract, package_module):
    if dig(simulation_contract, "run", "mode") == "external_axi":
        return render_external_axi(ir, resolution, contracts, module_name, simulation_contract)
    domains = resolution["clock_domains"]
    providers = contracts["providers"]
    scalar_ports = simulation_contract["external_ports"]
    validate_scalar_ports(scalar_ports)

    def render_external_target(memory):
        return next(
            (target for target in ir["targets"] if target["name"] == memory["target"]), None
        ) or fail_emit(
            f"simulation memory target {stringify(memory.get('target'))} is absent from resolved IR"
        )

    external_targets = [
        render_external_target(memory) for memory in simulation_contract["memories"]
    ]
    for target in external_targets:
        if dig(target, "endpoint", "protocol") != "axi4":
            fail_emit(f"simulation memory target {stringify(target.get('name'))} must use AXI4")
    boot_target = dig(simulation_contract, "firmware", "boot_target")
    mailbox = mailbox_contract(ir, simulation_contract)
    timeout = dig(simulation_contract, "run", "timeout_cycles")
    default_seed = dig(simulation_contract, "run", "seed")
    cpu = resolution["cpu"]
    (domain_logic, reset_deasserted) = clock_reset_logic(simulation_contract)
    reset_trigger_logic = runtime_reset_trigger_logic(resolution, external_targets)
    driven_inputs = []
    (pin_inputs, pin_logic) = pin_connection_logic(simulation_contract)
    if intersection(driven_inputs, pin_inputs):
        fail_emit("pin connection conflicts with a peripheral model input")
    driven_inputs = driven_inputs + pin_inputs
    scalar_logic = flat_map_values(
        scalar_port_logic(port, cpu, driven_inputs=driven_inputs)
        for port in sorted_entries(scalar_ports, key=lambda port: port["name"])
    )
    scalar_logic.extend(pin_logic)
    irq_widths = interrupt_widths(providers)
    target_logic = flat_map_values(
        target_declarations(ir, target, boot_target) for target in external_targets
    )
    connections = domain_connections(domains) + [
        f".{port['name']}({port['name']})"
        for port in sorted_entries(scalar_ports, key=lambda port: port["name"])
    ]
    connections = connections + [
        ".timer_irq_o(timer_irq)",
        ".software_irq_o(software_irq)",
        ".external_irq_o(external_irq)",
    ]
    connections.extend(
        [f".target_{target['name']}(target_{target['name']})" for target in external_targets]
    )
    mailbox_target_name = dig(simulation_contract, "observers", "mailbox", "target")
    memory_instances = [
        memory_instance(
            ir,
            resolution,
            target,
            boot_target,
            random_controls=target["name"] == mailbox_target_name,
        )
        for target in external_targets
    ]

    def render_outstanding(target):
        signal = f"target_{target['name']}"
        return f"{signal}.aw_valid || {signal}.w_valid || {signal}.b_valid || {signal}.ar_valid || {signal}.r_valid"

    outstanding = " || ".join(
        map(stringify, [render_outstanding(target) for target in external_targets])
    )

    def render_counter(target):
        name = target["name"]
        return [
            f"write_bursts_{name}",
            f"read_bursts_{name}",
            f"write_beats_{name}",
            f"read_beats_{name}",
        ]

    counters = flat_map_values(render_counter(target) for target in external_targets)
    master_count = len(ir["masters"])
    target_count = len(ir["targets"])
    local_id_width = dig(ir, "fabric", "local_id_width")
    mailbox_target = next(
        (target for target in external_targets if target["name"] == mailbox_target_name), None
    )
    if not has_value(mailbox_target):
        fail_emit(f"mailbox target {stringify(mailbox_target_name)} is not an external AXI memory")
    mailbox_signal = f"target_{mailbox_target['name']}"
    target_id_width = dig(mailbox_target, "endpoint", "id_width")
    prefix_width = difference(target_id_width, local_id_width)
    if prefix_width < 0:
        fail_emit("target ID width is smaller than local ID width")
    active_ports = [port for port in scalar_ports if port["name"].endswith("_master_active_o")]
    request_ports = [
        port
        for port in scalar_ports
        if match_pattern(port["name"], re.compile("_dma_(tx|rx)_request_o\\Z"))
    ]
    special_declarations = [
        f"  int unsigned activity_cycles_{port['name']} = 0, activity_rises_{port['name']} = 0;\n  logic activity_previous_{port['name']} = 1'b0;"
        for port in active_ports
    ]
    special_declarations.extend(
        [
            f"  int unsigned request_cycles_{port['name']} = 0, request_rises_{port['name']} = 0;\n  logic request_previous_{port['name']} = 1'b0;"
            for port in request_ports
        ]
    )

    def render_special_observer(port):
        name = port["name"]
        return f"""      if ({name}) activity_cycles_{name} <= activity_cycles_{name} + 1;
      if ({name} && !activity_previous_{name}) activity_rises_{name} <= activity_rises_{name} + 1;
      activity_previous_{name} <= {name};"""

    special_observers = [render_special_observer(port) for port in active_ports]

    def render_port(port):
        name = port["name"]
        return f"""      if ({name}) request_cycles_{name} <= request_cycles_{name} + 1;
      if ({name} && !request_previous_{name}) request_rises_{name} <= request_rises_{name} + 1;
      request_previous_{name} <= {name};"""

    special_observers.extend([render_port(port) for port in request_ports])

    def render_special_reset(port):
        name = port["name"]
        return [
            f"activity_cycles_{name} <= 0;",
            f"activity_rises_{name} <= 0;",
            f"activity_previous_{name} <= 1'b0;",
        ]

    special_resets = flat_map_values(render_special_reset(port) for port in active_ports)

    def render_port_2(port):
        name = port["name"]
        return [
            f"request_cycles_{name} <= 0;",
            f"request_rises_{name} <= 0;",
            f"request_previous_{name} <= 1'b0;",
        ]

    special_resets.extend(flat_map_values(render_port_2(port) for port in request_ports))
    require_special_activity = dig(simulation_contract, "run", "require_special_activity")
    required_activity = [
        f"activity_cycles_{port['name']} == 0 || activity_rises_{port['name']} == 0"
        for port in (active_ports if has_value(require_special_activity) else [])
    ]
    if not has_value(require_special_activity) or not request_ports:
        required_requests = []
    else:
        required_requests = [
            " + ".join(map(stringify, [f"request_rises_{port['name']}" for port in request_ports]))
            + " == 0"
        ]
    master_expectations = simulation_contract["master_expectations"]
    master_min_accepted_values = ", ".join(
        map(stringify, [entry["min_accepted"] for entry in master_expectations])
    )
    master_min_completed_values = ", ".join(
        map(stringify, [entry["min_completed"] for entry in master_expectations])
    )
    master_max_response_errors_values = ", ".join(
        map(stringify, [entry["max_response_errors"] for entry in reverse(master_expectations)])
    )
    master_max_decerr_values = ", ".join(
        map(stringify, [entry["max_decerr"] for entry in reverse(master_expectations)])
    )

    def render_master_threshold_override(expectation):
        index = expectation["index"]
        checks = []
        if expectation["min_accepted"] > 0:
            checks.append(
                f"master_min_accepted[{index}] < {stringify(expectation['min_accepted'])}"
            )
        if expectation["min_completed"] > 0:
            checks.append(
                f"master_min_completed[{index}] < {stringify(expectation['min_completed'])}"
            )
        lines = [
            f"""void'($value$plusargs("SOCGEN_MIN_ACCEPTED_{index}=%d", master_min_accepted[{index}]));""",
            f"""void'($value$plusargs("SOCGEN_MIN_COMPLETED_{index}=%d", master_min_completed[{index}]));""",
        ]
        if checks:
            lines.append(
                f"""if ({stringify(" || ".join(map(stringify, checks)))}) $fatal(1, "SOCGEN_PROJECT_BOOT_FAIL master threshold override cannot lower contract index={index}");"""
            )
        return lines

    master_threshold_overrides = flat_map_values(
        render_master_threshold_override(expectation) for expectation in master_expectations
    )
    metric_failure = " || ".join(
        map(stringify, required_activity + required_requests + ["memory_id_error_count != 0"])
    )
    overlap_report = "0"
    interleave_report = "0"

    def render_master_report(expectation):
        index = expectation["index"]
        name = expectation["name"]
        return f"""$display("SOCGEN_MASTER_OBSERVER name={name} index={index} required={stringify(1 if has_value(expectation["required"]) else 0)} accepted=%0d completed=%0d outstanding=%0d hwm=%0d command_stall=%0d response_stall=%0d wait_max=%0d service_gap=%0d response_errors=%0d decerr=%0d overflow=%0b", master_accepted_count[{index}], master_completed_count[{index}], master_outstanding[{index}], master_outstanding_hwm[{index}], master_command_stall_cycles[{index}], master_response_stall_cycles[{index}], master_command_wait_max[{index}], master_max_service_gap[{index}], master_response_error_count[{index}], decerr_count[{index}], master_overflow_status[{index}]);"""

    master_reports = [render_master_report(expectation) for expectation in master_expectations]
    if not active_ports:
        active_cycles_sum = "0"
    else:
        active_cycles_sum = " + ".join(
            map(stringify, [f"activity_cycles_{port['name']}" for port in active_ports])
        )
    if not active_ports:
        active_rises_sum = "0"
    else:
        active_rises_sum = " + ".join(
            map(stringify, [f"activity_rises_{port['name']}" for port in active_ports])
        )
    if not request_ports:
        request_rises_sum = "0"
    else:
        request_rises_sum = " + ".join(
            map(stringify, [f"request_rises_{port['name']}" for port in request_ports])
        )
    uart_tx = dig(simulation_contract, "observers", "console", "tx_port")
    reference_domain = dig(simulation_contract, "run", "reference_clock_domain")
    fabric = domains[reference_domain]
    fabric_clock = fabric["clock_port"]
    fabric_reset = fabric["reset_port"]
    if fabric["reset_active"] == "high":
        fabric_deasserted = f"!{stringify(fabric_reset)}"
    else:
        fabric_deasserted = fabric_reset
    return """`timescale 1ns/1ps
`ifndef SOCGEN_PROJECT_FIRMWARE_MEM
`define SOCGEN_PROJECT_FIRMWARE_MEM \"\"
`endif
// Generated schema-2 simulation harness. Do not edit.
module {};
  import {}::*;
{}
{}
{}
  logic [{}:0] timer_irq;
  logic [{}:0] software_irq;
  logic [{}:0] external_irq;
  int unsigned uart_start_count = 0;
  int unsigned simulation_seed = TbDefaultSeed;
  logic saw_timer_irq = 1'b0, saw_software_irq = 1'b0, saw_external_irq = 1'b0;
  logic fabric_idle;
  logic [{}:0][31:0] decerr_count, master_cdc_high_water;
  logic [{}:0][31:0] master_accepted_count, master_completed_count;
  logic [{}:0][31:0] master_outstanding, master_outstanding_hwm;
  logic [{}:0][31:0] master_command_stall_cycles, master_response_stall_cycles;
  logic [{}:0][31:0] master_command_wait_max, master_max_service_gap;
  logic [{}:0][31:0] master_response_error_count;
  logic [{}:0] master_overflow_status;
  int unsigned master_min_accepted [0:{}] = '{{{}}};
  int unsigned master_min_completed [0:{}] = '{{{}}};
  logic [{}:0][31:0] master_max_response_errors = '{{{}}};
  logic [{}:0][31:0] master_max_decerr = '{{{}}};
  logic [{}:0][31:0] scoreboard_min_accepted, scoreboard_min_completed;
  logic master_scoreboard_failure;
  logic [31:0] master_scoreboard_failure_index, master_scoreboard_failure_reason;
  logic finish_pass, finish_failure;
  logic [31:0] finish_failure_reason;
  logic [{}:0][31:0] target_cdc_high_water, target_queue_high_water;
  logic [{}:0][31:0] memory_master_accept_count;
  logic [31:0] memory_id_error_count, memory_wait_max;
  logic memory_random_wait_enable = 1'b0;
  int unsigned memory_random_wait_seed = {};
  logic [1:0] memory_random_wait_mode = 2'b00;
  logic post_reset_mailbox_write_pending = 1'b0;
  logic post_reset_mailbox_write_seen = 1'b0;
  logic [{}:0] post_reset_mailbox_write_id = '0;
{}
{}

  socgen_{}_design_top i_dut (
    {}
  );
{}

  always_comb begin
    for (int unsigned master = 0; master < {}; master++) begin
      scoreboard_min_accepted[master] = master_min_accepted[master];
      scoreboard_min_completed[master] = master_min_completed[master];
    end
  end

  socgen_tb_master_scoreboard #(.NumMasters(TbNumMasters)) i_master_scoreboard (
    .accepted_i(master_accepted_count), .completed_i(master_completed_count),
    .outstanding_i(master_outstanding), .response_error_i(master_response_error_count),
    .decerr_i(decerr_count), .overflow_i(master_overflow_status),
    .min_accepted_i(scoreboard_min_accepted), .min_completed_i(scoreboard_min_completed),
    .max_response_errors_i(master_max_response_errors), .max_decerr_i(master_max_decerr),
    .failure_o(master_scoreboard_failure), .failure_master_o(master_scoreboard_failure_index),
    .failure_reason_o(master_scoreboard_failure_reason));

  socgen_tb_axi_monitor #(
    .NumMasters(TbNumMasters), .LocalIdWidth(TbLocalIdWidth)
  ) i_mailbox_axi_monitor (
    .clk_i({}), .rst_ni({}), .axi({}),
    .accepted_by_master_o(memory_master_accept_count),
    .id_error_count_o(memory_id_error_count), .command_wait_max_o(memory_wait_max));

  socgen_tb_finish_checker i_finish_checker (
    .mailbox_i({}),
    .pass_value_i(TbPassValue),
    .fail_value_i(TbFailValue),
    .outstanding_i({}),
    .observation_failure_i(uart_start_count == 0 || !saw_timer_irq ||
                           !saw_software_irq || !saw_external_irq),
    .fabric_idle_i(fabric_idle), .metric_failure_i({}),
    .master_scoreboard_failure_i(master_scoreboard_failure),
    .pass_o(finish_pass), .failure_o(finish_failure), .failure_reason_o(finish_failure_reason));

  always @(negedge {} or posedge socgen_runtime_reset_active) begin
    if (socgen_runtime_reset_active)
      uart_start_count <= 0;
    else if ({})
      uart_start_count <= uart_start_count + 1;
  end
  always @(posedge {} or posedge socgen_runtime_reset_active) begin
    if (socgen_runtime_reset_active) begin
      saw_timer_irq <= 1'b0;
      saw_software_irq <= 1'b0;
      saw_external_irq <= 1'b0;
{}
    end else if ({}) begin
      saw_timer_irq <= saw_timer_irq || (|timer_irq);
      saw_software_irq <= saw_software_irq || (|software_irq);
      saw_external_irq <= saw_external_irq || (|external_irq);
{}
    end
  end
  always @(posedge {} or posedge socgen_runtime_reset_active) begin
    if (socgen_runtime_reset_active) begin
      post_reset_mailbox_write_pending <= 1'b0;
      post_reset_mailbox_write_seen <= 1'b0;
      post_reset_mailbox_write_id <= '0;
    end
    else if (socgen_runtime_reset_done && {}.aw_valid && {}.aw_ready &&
             {}.aw_addr == 32'h{}) begin
      post_reset_mailbox_write_pending <= 1'b1;
      post_reset_mailbox_write_id <= {}.aw_id;
    end else if (post_reset_mailbox_write_pending && {}.b_valid &&
                 {}.b_ready &&
                 {}.b_id == post_reset_mailbox_write_id) begin
      post_reset_mailbox_write_pending <= 1'b0;
      post_reset_mailbox_write_seen <= 1'b1;
    end
  end

  initial begin
    void'($value$plusargs(\"SOCGEN_SEED=%d\", simulation_seed));
    void'($value$plusargs(\"SOCGEN_RANDOM_WAIT=%d\", memory_random_wait_enable));
    void'($value$plusargs(\"SOCGEN_RANDOM_WAIT_SEED=%d\", memory_random_wait_seed));
    void'($value$plusargs(\"SOCGEN_RANDOM_WAIT_MODE=%d\", memory_random_wait_mode));
{}
    wait ({});
    for (int unsigned cycle = 0; cycle < TbTimeoutCycles; cycle++) begin
      @(posedge {});
      if (finish_failure && finish_failure_reason == 1) begin
        $fatal(1, \"SOCGEN_PROJECT_BOOT_FAIL mailbox=%08x stage=%08x got=%08x expected=%08x\",
               {}, {},
               {}, {});
      end
      if ({} == TbPassValue &&
          (!socgen_runtime_reset_requested ||
           (socgen_runtime_reset_done && post_reset_mailbox_write_seen))) begin
        for (int unsigned drain = 0;
             drain < 4096 && (!fabric_idle || {});
             drain++) @(posedge {});
        if (finish_failure && finish_failure_reason == 2)
          $fatal(1, \"SOCGEN_PROJECT_BOOT_FAIL outstanding transaction after drain\");
        if (finish_failure && finish_failure_reason == 3)
          $fatal(1, \"SOCGEN_PROJECT_BOOT_FAIL observation uart=%0d irq=%0b/%0b/%0b\",
                 uart_start_count, saw_timer_irq, saw_software_irq, saw_external_irq);
        if (finish_failure && finish_failure_reason == 4)
          $fatal(1, \"SOCGEN_PROJECT_BOOT_FAIL fabric_idle=%0b id_errors=%0d active=%0d/%0d overlap=%0d interleave=%0d requests=%0d cdc_hwm=%0d wait_max=%0d\",
                 fabric_idle, memory_id_error_count, {}, {},
                 {}, {}, {}, |master_cdc_high_water, memory_wait_max);
        if (finish_failure && finish_failure_reason == 5)
          $fatal(1, \"SOCGEN_PROJECT_BOOT_FAIL master_index=%0d scoreboard_reason=%0d accepted=%0d completed=%0d outstanding=%0d response_errors=%0d/%0d decerr=%0d/%0d\",
                 master_scoreboard_failure_index, master_scoreboard_failure_reason,
                 master_accepted_count[master_scoreboard_failure_index],
                 master_completed_count[master_scoreboard_failure_index],
                 master_outstanding[master_scoreboard_failure_index],
                 master_response_error_count[master_scoreboard_failure_index],
                 master_max_response_errors[master_scoreboard_failure_index],
                 decerr_count[master_scoreboard_failure_index],
                 master_max_decerr[master_scoreboard_failure_index]);
        if (!finish_pass)
          $fatal(1, \"SOCGEN_PROJECT_BOOT_FAIL unknown finish reason=%0d\", finish_failure_reason);
{}
        $display(\"SOCGEN_PROJECT_BOOT_PASS config={} seed=%0d cycles=%0d uart=%0d irq=plic+software+timer mailbox=%08x transactions=%0d all_master_observer=1 id_errors=%0d active=%0d/%0d overlap=%0d interleave=%0d requests=%0d cdc_hwm=%0d wait_max=%0d runtime_reset=%0d/%0d restart_write=%0d\",
                 simulation_seed, cycle, uart_start_count, {}, {},
                 memory_id_error_count, {}, {}, {}, {}, {},
                 |master_cdc_high_water, memory_wait_max,
                 socgen_runtime_reset_done, socgen_runtime_reset_requested,
                 post_reset_mailbox_write_seen);
        $finish;
      end
    end
    if ({} != 32'h{}) begin
{}
      $fatal(1, \"SOCGEN_PROJECT_BOOT_TIMEOUT cycles={} mailbox=%08x stage=%08x got=%08x expected=%08x fabric_idle=%0b\",
             {}, {},
             {}, {}, fabric_idle);
    end
  end
endmodule
""".format(
        stringify(module_name),
        stringify(package_module),
        stringify("\n".join(map(stringify, domain_logic))),
        stringify("\n".join(map(stringify, reset_trigger_logic))),
        stringify("\n".join(map(stringify, scalar_logic))),
        stringify(irq_widths["timer"] - 1),
        stringify(irq_widths["software"] - 1),
        stringify(irq_widths["external"] - 1),
        stringify(master_count - 1),
        stringify(master_count - 1),
        stringify(master_count - 1),
        stringify(master_count - 1),
        stringify(master_count - 1),
        stringify(master_count - 1),
        stringify(master_count - 1),
        stringify(master_count - 1),
        stringify(master_min_accepted_values),
        stringify(master_count - 1),
        stringify(master_min_completed_values),
        stringify(master_count - 1),
        stringify(master_max_response_errors_values),
        stringify(master_count - 1),
        stringify(master_max_decerr_values),
        stringify(master_count - 1),
        stringify(target_count - 1),
        stringify(master_count - 1),
        stringify(default_seed),
        stringify(target_id_width - 1),
        stringify("\n".join(map(stringify, special_declarations))),
        stringify("\n".join(map(stringify, target_logic))),
        stringify(ir["config"]),
        stringify(
            ",\n      ".join(
                map(
                    stringify,
                    connections
                    + [
                        ".fabric_idle_o(fabric_idle)",
                        ".decerr_count_o(decerr_count)",
                        ".master_accepted_count_o(master_accepted_count)",
                        ".master_completed_count_o(master_completed_count)",
                        ".master_outstanding_o(master_outstanding)",
                        ".master_outstanding_hwm_o(master_outstanding_hwm)",
                        ".master_command_stall_cycles_o(master_command_stall_cycles)",
                        ".master_response_stall_cycles_o(master_response_stall_cycles)",
                        ".master_overflow_status_o(master_overflow_status)",
                        ".master_command_wait_max_o(master_command_wait_max)",
                        ".master_max_service_gap_o(master_max_service_gap)",
                        ".master_response_error_count_o(master_response_error_count)",
                        ".master_cdc_high_water_o(master_cdc_high_water)",
                        ".target_cdc_high_water_o(target_cdc_high_water)",
                        ".target_queue_high_water_o(target_queue_high_water)",
                    ],
                )
            )
        ),
        stringify("\n".join(map(stringify, memory_instances))),
        stringify(master_count),
        stringify(fabric_clock),
        stringify(fabric_deasserted),
        stringify(mailbox_signal),
        stringify(mailbox["expression"]),
        stringify("1'b0" if not outstanding else outstanding),
        stringify(metric_failure),
        stringify(uart_tx),
        stringify(fabric_deasserted),
        stringify(fabric_clock),
        stringify("\n".join(map(stringify, [f"      {line}" for line in special_resets]))),
        stringify(fabric_deasserted),
        stringify("\n".join(map(stringify, special_observers))),
        stringify(fabric_clock),
        stringify(mailbox_signal),
        stringify(mailbox_signal),
        stringify(mailbox_signal),
        stringify("%08x" % (mailbox["address"],)),
        stringify(mailbox_signal),
        stringify(mailbox_signal),
        stringify(mailbox_signal),
        stringify(mailbox_signal),
        stringify(
            "\n".join(map(stringify, [f"    {line}" for line in master_threshold_overrides]))
        ),
        stringify(reset_deasserted),
        stringify(fabric_clock),
        stringify(mailbox["expression"]),
        stringify(mailbox["stage_expression"]),
        stringify(mailbox["got_expression"]),
        stringify(mailbox["expected_expression"]),
        stringify(mailbox["expression"]),
        stringify("1'b0" if not outstanding else outstanding),
        stringify(fabric_clock),
        stringify(active_cycles_sum),
        stringify(active_rises_sum),
        stringify(overlap_report),
        stringify(interleave_report),
        stringify(request_rises_sum),
        stringify("\n".join(map(stringify, [f"        {line}" for line in master_reports]))),
        stringify(ir["config"]),
        stringify(mailbox["expression"]),
        stringify(" + ".join(map(stringify, counters))),
        stringify(active_cycles_sum),
        stringify(active_rises_sum),
        stringify(overlap_report),
        stringify(interleave_report),
        stringify(request_rises_sum),
        stringify(mailbox["expression"]),
        stringify("%08x" % (mailbox["pass_value"],)),
        stringify("\n".join(map(stringify, [f"      {line}" for line in master_reports]))),
        stringify(timeout),
        stringify(mailbox["expression"]),
        stringify(mailbox["stage_expression"]),
        stringify(mailbox["got_expression"]),
        stringify(mailbox["expected_expression"]),
    )


def render_external_axi(ir, resolution, contracts, module_name, simulation_contract):
    domains = resolution["clock_domains"]
    providers = contracts["providers"]
    master = contracts["master"]
    endpoint = next(
        (
            entry
            for entry in master["bus_endpoints"]
            if entry.get("direction") == "external_initiator"
        ),
        None,
    )
    if not has_value(endpoint):
        fail_emit("external AXI simulation lacks an external initiator endpoint")
    if endpoint["protocol"] != "axi4":
        fail_emit("external AXI runtime requires AXI4")
    scalar_ports = simulation_contract["external_ports"]
    validate_scalar_ports(scalar_ports)

    def render_external_target_2(memory):
        return next(
            (target for target in ir["targets"] if target["name"] == memory["target"]), None
        ) or fail_emit(
            f"simulation memory target {stringify(memory.get('target'))} is absent from resolved IR"
        )

    external_targets = [
        render_external_target_2(memory) for memory in simulation_contract["memories"]
    ]
    for target in external_targets:
        if dig(target, "endpoint", "protocol") != "axi4":
            fail_emit(f"simulation memory target {stringify(target.get('name'))} must use AXI4")
    data_memory = next(
        (memory for memory in simulation_contract["memories"] if memory["role"] == "data"), None
    )
    if not has_value(data_memory):
        fail_emit("external AXI runtime requires one data memory")
    data_region = max(
        [region for region in ir["regions"] if region["target"] == data_memory["target"]],
        key=lambda region: difference(region["end"], region["start"]),
        default=None,
    )
    if not has_value(data_region):
        fail_emit("external AXI data memory lacks an address region")
    probe_address = unmapped_probe_address(ir)
    timeout = dig(simulation_contract, "run", "timeout_cycles")
    default_seed = dig(simulation_contract, "run", "seed")
    cpu = resolution["cpu"]
    (domain_logic, reset_deasserted) = clock_reset_logic(simulation_contract)
    (driven_inputs, pin_logic) = pin_connection_logic(simulation_contract)
    scalar_logic = flat_map_values(
        scalar_port_logic(port, cpu, driven_inputs=driven_inputs)
        for port in sorted_entries(scalar_ports, key=lambda port: port["name"])
    )
    scalar_logic.extend(pin_logic)
    irq_widths = interrupt_widths(providers)
    target_logic = flat_map_values(
        target_declarations(ir, target, dig(simulation_contract, "firmware", "boot_target"))
        for target in external_targets
    )
    connections = domain_connections(domains) + [
        f".{port['name']}({port['name']})"
        for port in sorted_entries(scalar_ports, key=lambda port: port["name"])
    ]
    connections = connections + [
        ".master_core(master_core)",
        ".timer_irq_o(timer_irq)",
        ".software_irq_o(software_irq)",
        ".external_irq_o(external_irq)",
    ]
    connections.extend(
        [f".target_{target['name']}(target_{target['name']})" for target in external_targets]
    )
    boot_target = dig(simulation_contract, "firmware", "boot_target")
    memory_instances = [
        memory_instance(ir, resolution, target, boot_target, controls=True)
        for target in external_targets
    ]

    def render_outstanding_2(target):
        signal = f"target_{target['name']}"
        return [
            f"{signal}.aw_valid",
            f"{signal}.w_valid",
            f"{signal}.b_valid",
            f"{signal}.ar_valid",
            f"{signal}.r_valid",
        ]

    outstanding = " || ".join(
        map(
            stringify,
            [
                "master_core.aw_valid",
                "master_core.w_valid",
                "master_core.b_valid",
                "master_core.ar_valid",
                "master_core.r_valid",
            ]
            + flat_map_values(render_outstanding_2(target) for target in external_targets),
        )
    )

    def render_counter_2(target):
        name = target["name"]
        return [
            f"write_bursts_{name}",
            f"read_bursts_{name}",
            f"write_beats_{name}",
            f"read_beats_{name}",
        ]

    counters = flat_map_values(render_counter_2(target) for target in external_targets)
    reference_domain = dig(simulation_contract, "run", "reference_clock_domain")
    fabric = domains[reference_domain]
    fabric_clock = fabric["clock_port"]
    fabric_reset = fabric["reset_port"]
    if fabric["reset_active"] == "high":
        fabric_reset_ni = f"~{stringify(fabric_reset)}"
    else:
        fabric_reset_ni = fabric_reset
    driver_module = f"socgen_{ir['config']}_external_axi_driver"
    top = """`timescale 1ns/1ps
`ifndef SOCGEN_PROJECT_FIRMWARE_MEM
`define SOCGEN_PROJECT_FIRMWARE_MEM ""
`endif
// Generated schema-2 external AXI transaction harness. Do not edit.
module {};
  import axi_pkg::*;
{}
  assign socgen_runtime_reset_triggers = \'0;
{}
  logic [{}:0] timer_irq;
  logic [{}:0] software_irq;
  logic [{}:0] external_irq;
  logic memory_error_enable;
  logic [31:0] memory_error_address, memory_error_mask;
  logic driver_done, driver_pass;
  int unsigned driver_checks, driver_b_stalls, driver_r_stalls;
  int unsigned simulation_seed = {};
  AXI_BUS #(.AXI_ADDR_WIDTH({}),
            .AXI_DATA_WIDTH({}),
            .AXI_ID_WIDTH({}), .AXI_USER_WIDTH(1)) master_core ();
{}

  socgen_{}_design_top i_dut (
    {}
  );
{}

  {} i_driver (
    .clk_i({}), .rst_ni({}), .axi(master_core),
    .error_enable_o(memory_error_enable), .error_address_o(memory_error_address),
    .error_mask_o(memory_error_mask), .done_o(driver_done), .pass_o(driver_pass),
    .checked_transactions_o(driver_checks), .b_stall_cycles_o(driver_b_stalls),
    .r_stall_cycles_o(driver_r_stalls)
  );

  initial begin
    void\'($value$plusargs("SOCGEN_SEED=%d", simulation_seed));
    wait ({});
    for (int unsigned cycle = 0; cycle < {}; cycle++) begin
      @(posedge {});
      if (driver_done) begin
        repeat (32) @(posedge {});
        if (!driver_pass)
          $fatal(1, "SOCGEN_EXTERNAL_AXI_FAIL checks=%0d", driver_checks);
        if ({})
          $fatal(1, "SOCGEN_EXTERNAL_AXI_FAIL outstanding transaction after drain");
        $display("SOCGEN_EXTERNAL_AXI_PASS config={} seed=%0d cycles=%0d checked=%0d b_stall=%0d r_stall=%0d transactions=%0d error_response=recoverable_bus_error decerr_checks=2 recovery_okay=2",
                 simulation_seed, cycle, driver_checks, driver_b_stalls, driver_r_stalls,
                 {});
        $finish;
      end
    end
    if (!driver_done)
      $fatal(1, "SOCGEN_EXTERNAL_AXI_FAIL timeout cycles={} checked=%0d", driver_checks);
  end
endmodule
""".format(
        stringify(module_name),
        stringify("\n".join(map(stringify, domain_logic))),
        stringify("\n".join(map(stringify, scalar_logic))),
        stringify(irq_widths["timer"] - 1),
        stringify(irq_widths["software"] - 1),
        stringify(irq_widths["external"] - 1),
        stringify(default_seed),
        stringify(endpoint["address_width"]),
        stringify(endpoint["data_width"]),
        stringify(endpoint["id_width"]),
        stringify("\n".join(map(stringify, target_logic))),
        stringify(ir["config"]),
        stringify(",\n      ".join(map(stringify, connections))),
        stringify("\n".join(map(stringify, memory_instances))),
        stringify(driver_module),
        stringify(fabric_clock),
        stringify(fabric_reset_ni),
        stringify(reset_deasserted),
        stringify(timeout),
        stringify(fabric_clock),
        stringify(fabric_clock),
        stringify(outstanding),
        stringify(ir["config"]),
        stringify(" + ".join(map(stringify, counters))),
        stringify(timeout),
    )
    return (
        top
        + "\n"
        + external_axi_driver(
            driver_module,
            endpoint["data_width"],
            endpoint["id_width"],
            data_region["start"],
            probe_address,
        )
    )


def render_config_package(ir, simulation_contract, package_module):
    mailbox = dig(simulation_contract, "observers", "mailbox")
    return f"""// Generated simulation constants only. Checker behavior lives in sim/tb/socgen.
package {stringify(package_module)};
  localparam int unsigned TbNumMasters = {len(ir["masters"])};
  localparam int unsigned TbNumTargets = {len(ir["targets"])};
  localparam int unsigned TbLocalIdWidth = {stringify(dig(ir, "fabric", "local_id_width"))};
  localparam int unsigned TbTimeoutCycles = {stringify(dig(simulation_contract, "run", "timeout_cycles"))};
  localparam int unsigned TbDefaultSeed = {stringify(dig(simulation_contract, "run", "seed"))};
  localparam logic [31:0] TbPassValue = 32'h{stringify("%08x" % (mailbox["pass_value"],))};
  localparam logic [31:0] TbFailValue = 32'h{stringify("%08x" % (mailbox["fail_value"],))};
endpackage
"""


def repository_source(path):
    return stringify(
        os.path.relpath(Path(path), Path(absolute_path("../../../..", os.path.dirname(__file__))))
    )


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


def unmapped_probe_address(ir):
    candidate = (1 << dig(ir, "fabric", "address_width")) - 4096
    while candidate >= 0:
        if not any(
            candidate >= region["start"] and candidate < region["end"] for region in ir["regions"]
        ):
            return candidate
        candidate = candidate - 4096
    return fail_emit("external AXI runtime cannot find an unmapped probe address")


def external_axi_driver(module_name, data_width, id_width, data_base, unmapped_address):
    return f"""module {module_name} (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Master axi,
  output logic error_enable_o,
  output logic [31:0] error_address_o,
  output logic [31:0] error_mask_o,
  output logic done_o,
  output logic pass_o,
  output int unsigned checked_transactions_o,
  output int unsigned b_stall_cycles_o,
  output int unsigned r_stall_cycles_o
);
  import axi_pkg::*;
  localparam int unsigned DataWidth = {data_width};
  localparam int unsigned IdWidth = {stringify(id_width)};
  localparam int unsigned StrbWidth = DataWidth / 8;
  localparam logic [2:0] TransferSize = 3'($clog2(StrbWidth));
  localparam logic [31:0] DataBase = 32'h{stringify("%08x" % (data_base,))};
  localparam logic [31:0] UnmappedAddress = 32'h{stringify("%08x" % (unmapped_address,))};
  localparam logic [DataWidth-1:0] LowerHalfMask = {{DataWidth{{1'b1}}}} >> (DataWidth / 2);
  int unsigned errors;

  function automatic logic [DataWidth-1:0] beat_pattern(
    input logic [DataWidth-1:0] base_data,
    input int unsigned beat
  );
    return base_data + DataWidth'(beat);
  endfunction

  task automatic idle_master;
    begin
      axi.aw_id = '0; axi.aw_addr = '0; axi.aw_len = '0; axi.aw_size = TransferSize;
      axi.aw_burst = BURST_INCR; axi.aw_lock = 1'b0; axi.aw_cache = '0; axi.aw_prot = '0;
      axi.aw_qos = '0; axi.aw_region = '0; axi.aw_atop = '0; axi.aw_user = '0; axi.aw_valid = 1'b0;
      axi.w_data = '0; axi.w_strb = '0; axi.w_last = 1'b0; axi.w_user = '0; axi.w_valid = 1'b0;
      axi.b_ready = 1'b0;
      axi.ar_id = '0; axi.ar_addr = '0; axi.ar_len = '0; axi.ar_size = TransferSize;
      axi.ar_burst = BURST_INCR; axi.ar_lock = 1'b0; axi.ar_cache = '0; axi.ar_prot = '0;
      axi.ar_qos = '0; axi.ar_region = '0; axi.ar_user = '0; axi.ar_valid = 1'b0;
      axi.r_ready = 1'b0;
    end
  endtask

  task automatic write_burst(
    input logic [31:0] address,
    input logic [IdWidth-1:0] id,
    input int unsigned beats,
    input logic [DataWidth-1:0] base_data,
    input logic [StrbWidth-1:0] strobe,
    input int unsigned response_stall,
    input logic [1:0] expected_response
  );
    logic [1:0] response;
    logic [IdWidth-1:0] response_id;
    begin
      @(negedge clk_i);
      axi.aw_id = id; axi.aw_addr = address; axi.aw_len = 8'(beats - 1);
      axi.aw_size = TransferSize; axi.aw_burst = BURST_INCR; axi.aw_valid = 1'b1;
      do @(posedge clk_i); while (!axi.aw_ready);
      @(negedge clk_i); axi.aw_valid = 1'b0;
      for (int unsigned beat = 0; beat < beats; beat++) begin
        axi.w_data = beat_pattern(base_data, beat); axi.w_strb = strobe;
        axi.w_last = (beat == beats - 1); axi.w_valid = 1'b1;
        do @(posedge clk_i); while (!axi.w_ready);
        @(negedge clk_i); axi.w_valid = 1'b0;
      end
      repeat (response_stall) begin
        @(posedge clk_i);
        if (axi.b_valid && !axi.b_ready) b_stall_cycles_o++;
      end
      @(negedge clk_i); axi.b_ready = 1'b1;
      do @(posedge clk_i); while (!axi.b_valid);
      response = axi.b_resp; response_id = axi.b_id;
      @(negedge clk_i); axi.b_ready = 1'b0;
      checked_transactions_o++;
      if (response !== expected_response || response_id !== id) begin
        errors++;
        $display("SOCGEN_EXTERNAL_AXI_CHECK_FAIL channel=B addr=%08h id=%0h/%0h resp=%0h/%0h",
                 address, response_id, id, response, expected_response);
      end
    end
  endtask

  task automatic read_burst(
    input logic [31:0] address,
    input logic [IdWidth-1:0] id,
    input int unsigned beats,
    input logic [DataWidth-1:0] expected_base,
    input int unsigned response_stall,
    input logic [1:0] expected_response,
    input logic check_data
  );
    logic [DataWidth-1:0] data;
    logic [1:0] response;
    logic [IdWidth-1:0] response_id;
    logic last;
    begin
      @(negedge clk_i);
      axi.ar_id = id; axi.ar_addr = address; axi.ar_len = 8'(beats - 1);
      axi.ar_size = TransferSize; axi.ar_burst = BURST_INCR; axi.ar_valid = 1'b1;
      do @(posedge clk_i); while (!axi.ar_ready);
      @(negedge clk_i); axi.ar_valid = 1'b0;
      for (int unsigned beat = 0; beat < beats; beat++) begin
        repeat (response_stall) begin
          @(posedge clk_i);
          if (axi.r_valid && !axi.r_ready) r_stall_cycles_o++;
        end
        @(negedge clk_i); axi.r_ready = 1'b1;
        do @(posedge clk_i); while (!axi.r_valid);
        data = axi.r_data; response = axi.r_resp; response_id = axi.r_id; last = axi.r_last;
        @(negedge clk_i); axi.r_ready = 1'b0;
        if (response !== expected_response || response_id !== id || last !== (beat == beats - 1) ||
            (check_data && data !== beat_pattern(expected_base, beat))) begin
          errors++;
          $display("SOCGEN_EXTERNAL_AXI_CHECK_FAIL channel=R addr=%08h beat=%0d id=%0h/%0h resp=%0h/%0h last=%0b data=%h expected=%h",
                   address, beat, response_id, id, response, expected_response, last,
                   data, beat_pattern(expected_base, beat));
        end
      end
      checked_transactions_o++;
    end
  endtask

  initial begin
    logic [DataWidth-1:0] original_data;
    logic [DataWidth-1:0] replacement_data;
    logic [DataWidth-1:0] partial_expected;
    logic [StrbWidth-1:0] partial_strobe;
    errors = 0; done_o = 1'b0; checked_transactions_o = 0;
    b_stall_cycles_o = 0; r_stall_cycles_o = 0;
    error_enable_o = 1'b0; error_address_o = '0; error_mask_o = 32'hffff_ffff;
    idle_master();
    wait (rst_ni === 1'b1);
    repeat (4) @(posedge clk_i);

    for (int unsigned length_index = 0; length_index < 4; length_index++) begin
      int unsigned beats;
      logic [31:0] address;
      logic [DataWidth-1:0] data;
      beats = 1 << length_index;
      address = DataBase + 32'h100 + length_index * 32'h80;
      data = DataWidth'(64'h1000_0000_0000_0000 + length_index * 64'h100);
      write_burst(address, IdWidth'(length_index + 1), beats, data, '1, 0, RESP_OKAY);
      read_burst(address, IdWidth'(length_index + 9), beats, data, 0, RESP_OKAY, 1'b1);
    end

    original_data = DataWidth'(64'h1122_3344_5566_7788);
    replacement_data = DataWidth'(64'haabb_ccdd_eeff_0011);
    partial_strobe = {{StrbWidth{{1'b1}}}} >> (StrbWidth / 2);
    partial_expected = (original_data & ~LowerHalfMask) | (replacement_data & LowerHalfMask);
    write_burst(DataBase + 32'h400, IdWidth'(17), 1, original_data, '1, 0, RESP_OKAY);
    write_burst(DataBase + 32'h400, IdWidth'(18), 1, replacement_data, '0, 0, RESP_OKAY);
    read_burst(DataBase + 32'h400, IdWidth'(19), 1, original_data, 0, RESP_OKAY, 1'b1);
    write_burst(DataBase + 32'h400, IdWidth'(20), 1, replacement_data, partial_strobe, 0, RESP_OKAY);
    read_burst(DataBase + 32'h400, IdWidth'(21), 1, partial_expected, 0, RESP_OKAY, 1'b1);

    write_burst(DataBase + 32'h500, IdWidth'(22), 1, DataWidth'(64'h5000), '1, 0, RESP_OKAY);
    read_burst(DataBase + 32'h500, IdWidth'(23), 1, DataWidth'(64'h5000), 0, RESP_OKAY, 1'b1);
    write_burst(DataBase + 32'h508, IdWidth'(24), 1, DataWidth'(64'h5008), '1, 1, RESP_OKAY);
    read_burst(DataBase + 32'h508, IdWidth'(25), 1, DataWidth'(64'h5008), 1, RESP_OKAY, 1'b1);
    write_burst(DataBase + 32'h510, IdWidth'(26), 1, DataWidth'(64'h5010), '1, 7, RESP_OKAY);
    read_burst(DataBase + 32'h510, IdWidth'(27), 1, DataWidth'(64'h5010), 7, RESP_OKAY, 1'b1);
    write_burst(DataBase + 32'h518, IdWidth'(28), 1, DataWidth'(64'h5018), '1, 32, RESP_OKAY);
    read_burst(DataBase + 32'h518, IdWidth'(29), 1, DataWidth'(64'h5018), 32, RESP_OKAY, 1'b1);

    write_burst(DataBase + 32'h600, IdWidth'(10), 1, DataWidth'(64'h6000), '1, 0, RESP_OKAY);
    fork
      write_burst(DataBase + 32'h608, IdWidth'(11), 2, DataWidth'(64'h6100), '1, 7, RESP_OKAY);
      read_burst(DataBase + 32'h600, IdWidth'(30), 1, DataWidth'(64'h6000), 7, RESP_OKAY, 1'b1);
    join

    error_address_o = DataBase + 32'h700; error_enable_o = 1'b1;
    repeat (2) @(posedge clk_i);
    write_burst(DataBase + 32'h700, IdWidth'(12), 1, DataWidth'(64'h7000), '1, 0, RESP_SLVERR);
    read_burst(DataBase + 32'h700, IdWidth'(13), 1, '0, 0, RESP_SLVERR, 1'b0);
    error_enable_o = 1'b0;
    write_burst(DataBase + 32'h708, IdWidth'(14), 1, DataWidth'(64'h7008), '1, 0, RESP_OKAY);
    read_burst(DataBase + 32'h708, IdWidth'(15), 1, DataWidth'(64'h7008), 0, RESP_OKAY, 1'b1);

    write_burst(UnmappedAddress, IdWidth'(16), 1, DataWidth'(64'hdead), '1, 0, RESP_DECERR);
    read_burst(UnmappedAddress, IdWidth'(31), 1, '0, 0, RESP_DECERR, 1'b0);
    write_burst(DataBase + 32'h780, IdWidth'(6), 1, DataWidth'(64'h7800), '1, 0, RESP_OKAY);
    read_burst(DataBase + 32'h780, IdWidth'(7), 1, DataWidth'(64'h7800), 0, RESP_OKAY, 1'b1);

    // RVALID/BVALID may arrive one cycle after the programmed 32-cycle
    // READY suppression begins, so at least 31 response-stall cycles
    // must be directly observable on each response channel.
    if (b_stall_cycles_o < 31 || r_stall_cycles_o < 31) begin
      errors++;
      $display("SOCGEN_EXTERNAL_AXI_CHECK_FAIL insufficient backpressure b=%0d r=%0d",
               b_stall_cycles_o, r_stall_cycles_o);
    end
    done_o = 1'b1;
  end

  always_comb pass_o = done_o && (errors == 0);
endmodule
"""


def mailbox_contract(ir, simulation_contract):
    contract = dig(simulation_contract, "observers", "mailbox")
    target = next((entry for entry in ir["targets"] if entry["name"] == contract["target"]), None)
    if not has_value(target):
        fail_emit(f"mailbox target {stringify(contract.get('target'))} is absent from resolved IR")
    bytes = dig(target, "endpoint", "data_width") // 8
    offset = contract["offset"]
    if offset < 12:
        fail_emit("mailbox diagnostic words require at least 12 preceding bytes")
    expressions = {
        "expression": memory_word_expression(target["name"], bytes, offset),
        "stage_expression": memory_word_expression(target["name"], bytes, contract["stage_offset"]),
        "expected_expression": memory_word_expression(
            target["name"], bytes, contract["expected_offset"]
        ),
        "got_expression": memory_word_expression(target["name"], bytes, contract["got_offset"]),
    }
    region = next(
        (
            entry
            for entry in ir["regions"]
            if entry["target"] == target["name"]
            and contract["offset"] < difference(entry["end"], entry["start"])
        ),
        None,
    )
    if not has_value(region):
        fail_emit(
            f"mailbox target {stringify(target.get('name'))} lacks a region covering offset {stringify(contract.get('offset'))}"
        )
    return {
        **expressions,
        **{
            "pass_value": contract["pass_value"],
            "fail_value": contract["fail_value"],
            "address": region["start"] + contract["offset"],
        },
    }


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

    lines = flat_map_values(
        build_line_2(clock, index) for (clock, index) in enumerate_values(clocks)
    )
    active_high_mask = sum(
        1 << index if reset["active"] == "high" else 0
        for (reset, index) in enumerate_values(resets)
    )
    lines.append(f"  logic [{stringify(len(resets) - 1)}:0] socgen_reset_bus;")
    lines.append("  logic socgen_runtime_reset_requested;")
    lines.append("  logic socgen_runtime_reset_active;")
    lines.append("  logic socgen_runtime_reset_done;")
    lines.append("  logic [5:1] socgen_runtime_reset_triggers;")
    for reset, index in enumerate_values(resets):
        lines.append(f"  logic {stringify(reset['port'])};")
        lines.append(f"  assign {stringify(reset['port'])} = socgen_reset_bus[{index}];")
    lines.append(
        f"  socgen_tb_reset_sequencer #(.NumResets({len(resets)}), .ReleaseCycles({stringify(lookup(release_cycles, 0))}), .ActiveHighMask({len(resets)}'h{stringify(number_text(active_high_mask, 16))})) i_reset_sequencer (.ref_clk_i({stringify(reference_clock['port'])}), .runtime_reset_triggers_i(socgen_runtime_reset_triggers), .reset_o(socgen_reset_bus), .runtime_reset_requested_o(socgen_runtime_reset_requested), .runtime_reset_active_o(socgen_runtime_reset_active), .runtime_reset_done_o(socgen_runtime_reset_done));"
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


def runtime_reset_trigger_logic(resolution, external_targets):
    target_signals = [f"target_{target['name']}" for target in external_targets]
    write_split = [
        f"(({signal}.aw_valid && {signal}.aw_ready) && !({signal}.w_valid && {signal}.w_ready))"
        for signal in target_signals
    ]
    b_response = [f"{signal}.b_valid" for signal in target_signals]
    r_response = [f"{signal}.r_valid" for signal in target_signals]
    apb_instances = sorted(
        [
            instance
            for instance in resolution["instances"]
            if instance["protocol"] == "apb4"
            and instance.get("island")
            and ("local_index" in instance)
        ],
        key=lambda instance: [instance["island"], instance["local_index"]],
    )

    def build_apb_wait(instance):
        signal = f"i_dut.i_provider.provider_{stringify(instance['island'])}[{stringify(instance['local_index'])}]"
        return f"({signal}.psel && {signal}.penable && !{signal}.pready)"

    apb_wait = [build_apb_wait(instance) for instance in apb_instances]
    lines = [
        "  assign socgen_runtime_reset_triggers[1] = fabric_idle;",
        f"""  assign socgen_runtime_reset_triggers[2] = {stringify("1'b0" if not write_split else " || ".join(map(stringify, write_split)))};""",
        f"""  assign socgen_runtime_reset_triggers[3] = {stringify("1'b0" if not b_response else " || ".join(map(stringify, b_response)))};""",
        f"""  assign socgen_runtime_reset_triggers[4] = {stringify("1'b0" if not r_response else " || ".join(map(stringify, r_response)))};""",
        f"""  assign socgen_runtime_reset_triggers[5] = {stringify("1'b0" if not apb_wait else " || ".join(map(stringify, apb_wait)))};""",
    ]
    if apb_instances:
        instance = lookup(apb_instances, 0)
        signal = f"i_dut.i_provider.provider_{stringify(instance['island'])}[{stringify(instance['local_index'])}]"
        clock_domain = instance["clock_domain"]
        clock = resolution["clock_domains"][clock_domain]["clock_port"]
        lines.extend(
            [
                "  int unsigned socgen_apb_wait_cycles = 0;",
                "  initial begin : socgen_apb_wait_injector",
                '    void\'($value$plusargs("SOCGEN_APB_WAIT_CYCLES=%d", socgen_apb_wait_cycles));',
                "    if (socgen_apb_wait_cycles > 256)",
                '      $fatal(1, "SOCGEN_APB_WAIT_CYCLES must be 0..256 cycles=%0d", socgen_apb_wait_cycles);',
                "    if (socgen_apb_wait_cycles != 0) begin",
                f"      wait ({signal}.psel && !{signal}.penable);",
                f"      force {signal}.pready = 1'b0;",
                '      $display("SOCGEN_APB_WAIT_ASSERT cycles=%0d", socgen_apb_wait_cycles);',
                f"      repeat (socgen_apb_wait_cycles) @(posedge {clock});",
                f"      release {signal}.pready;",
                '      $display("SOCGEN_APB_WAIT_RELEASE cycles=%0d", socgen_apb_wait_cycles);',
                "    end",
                "  end",
            ]
        )
    return lines


def memory_word_expression(target_name, bytes, offset):
    word = offset // bytes
    lane = offset % bytes
    if lane + 4 > bytes:
        fail_emit(f"mailbox diagnostic at offset {offset} crosses a memory word")
    return f"i_memory_{target_name}.i_memory.memory[{stringify(word)}][{stringify(lane * 8)} +: 32]"


def fail_emit(message):
    raise Error(message)
