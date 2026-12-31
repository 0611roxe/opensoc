"""Build project simulation sources and the firmware-driven testbench."""

import os
from pathlib import Path

import socgen.lib.contracts.simulation_contract as simulation_contract_module
from socgen.lib.emitters.external_axi_simulation import render_external_axi
from socgen.lib.emitters.simulation_bindings import Error as Error
from socgen.lib.emitters.simulation_bindings import (
    clock_reset_logic,
    domain_connections,
    fail_emit,
    interrupt_widths,
    memory_instance,
    memory_targets,
    outstanding_traffic,
    pin_connection_logic,
    scalar_port_logic,
    target_declarations,
    traffic_counters,
    validate_scalar_ports,
)
from socgen.lib.emitters.simulation_observers import activity_signals, master_signals
from socgen.lib.support import (
    absolute_path,
    dig,
    lookup,
    stringify,
)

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


def emit(ir: dict, fragment_contracts: dict) -> dict:
    try:
        resolution = dig(ir, "source_contract", "project_resolution") or {}
        if resolution.get("project_schema") != 2:
            return {"files": {}, "simulation_names": []}
        if fragment_contracts.get("master") is None:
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
    except simulation_contract_module.Error as error:
        fail_emit(str(error))
    except KeyError as error:
        return fail_emit(f"simulation contract is missing {error.args[0]}")


FIRMWARE_TESTBENCH = """`timescale 1ns/1ps
`ifndef SOCGEN_PROJECT_FIRMWARE_MEM
`define SOCGEN_PROJECT_FIRMWARE_MEM \"\"
`endif
// Generated schema-2 simulation harness. Do not edit.
module {module};
  import {package}::*;
{domain_logic}
{reset_trigger_logic}
{scalar_logic}
  logic [{timer_irq_msb}:0] timer_irq;
  logic [{software_irq_msb}:0] software_irq;
  logic [{external_irq_msb}:0] external_irq;
  int unsigned uart_start_count = 0;
  int unsigned simulation_seed = TbDefaultSeed;
  logic saw_timer_irq = 1'b0, saw_software_irq = 1'b0, saw_external_irq = 1'b0;
  logic fabric_idle;
  logic [{master_msb}:0][31:0] decerr_count, master_cdc_high_water;
  logic [{master_msb}:0][31:0] master_accepted_count, master_completed_count;
  logic [{master_msb}:0][31:0] master_outstanding, master_outstanding_hwm;
  logic [{master_msb}:0][31:0] master_command_stall_cycles, master_response_stall_cycles;
  logic [{master_msb}:0][31:0] master_command_wait_max, master_max_service_gap;
  logic [{master_msb}:0][31:0] master_response_error_count;
  logic [{master_msb}:0] master_overflow_status;
  int unsigned master_min_accepted [0:{master_msb}] = '{{{master_min_accepted}}};
  int unsigned master_min_completed [0:{master_msb}] = '{{{master_min_completed}}};
  logic [{master_msb}:0][31:0] master_max_response_errors = '{{{master_max_response_errors}}};
  logic [{master_msb}:0][31:0] master_max_decerr = '{{{master_max_decerr}}};
  logic [{master_msb}:0][31:0] scoreboard_min_accepted, scoreboard_min_completed;
  logic master_scoreboard_failure;
  logic [31:0] master_scoreboard_failure_index, master_scoreboard_failure_reason;
  logic finish_pass, finish_failure;
  logic [31:0] finish_failure_reason;
  logic [{target_msb}:0][31:0] target_cdc_high_water, target_queue_high_water;
  logic [{master_msb}:0][31:0] memory_master_accept_count;
  logic [31:0] memory_id_error_count, memory_wait_max;
  logic memory_random_wait_enable = 1'b0;
  int unsigned memory_random_wait_seed = {default_seed};
  logic [1:0] memory_random_wait_mode = 2'b00;
  logic post_reset_mailbox_write_pending = 1'b0;
  logic post_reset_mailbox_write_seen = 1'b0;
  logic [{target_id_msb}:0] post_reset_mailbox_write_id = '0;
{special_declarations}
{target_logic}

  socgen_{config}_design_top i_dut (
    {connections}
  );
{memory_instances}

  always_comb begin
    for (int unsigned master = 0; master < {master_count}; master++) begin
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
    .clk_i({fabric_clock}), .rst_ni({fabric_deasserted}), .axi({mailbox_signal}),
    .accepted_by_master_o(memory_master_accept_count),
    .id_error_count_o(memory_id_error_count), .command_wait_max_o(memory_wait_max));

  socgen_tb_finish_checker i_finish_checker (
    .mailbox_i({mailbox}),
    .pass_value_i(TbPassValue),
    .fail_value_i(TbFailValue),
    .outstanding_i({outstanding}),
    .observation_failure_i(uart_start_count == 0 || !saw_timer_irq ||
                           !saw_software_irq || !saw_external_irq),
    .fabric_idle_i(fabric_idle), .metric_failure_i({metric_failure}),
    .master_scoreboard_failure_i(master_scoreboard_failure),
    .pass_o(finish_pass), .failure_o(finish_failure), .failure_reason_o(finish_failure_reason));

  always @(negedge {uart_tx} or posedge socgen_runtime_reset_active) begin
    if (socgen_runtime_reset_active)
      uart_start_count <= 0;
    else if ({fabric_deasserted})
      uart_start_count <= uart_start_count + 1;
  end
  always @(posedge {fabric_clock} or posedge socgen_runtime_reset_active) begin
    if (socgen_runtime_reset_active) begin
      saw_timer_irq <= 1'b0;
      saw_software_irq <= 1'b0;
      saw_external_irq <= 1'b0;
{special_resets}
    end else if ({fabric_deasserted}) begin
      saw_timer_irq <= saw_timer_irq || (|timer_irq);
      saw_software_irq <= saw_software_irq || (|software_irq);
      saw_external_irq <= saw_external_irq || (|external_irq);
{special_observers}
    end
  end
  always @(posedge {fabric_clock} or posedge socgen_runtime_reset_active) begin
    if (socgen_runtime_reset_active) begin
      post_reset_mailbox_write_pending <= 1'b0;
      post_reset_mailbox_write_seen <= 1'b0;
      post_reset_mailbox_write_id <= '0;
    end
    else if (socgen_runtime_reset_done && {mailbox_signal}.aw_valid && {mailbox_signal}.aw_ready &&
             {mailbox_signal}.aw_addr == 32'h{mailbox_address}) begin
      post_reset_mailbox_write_pending <= 1'b1;
      post_reset_mailbox_write_id <= {mailbox_signal}.aw_id;
    end else if (post_reset_mailbox_write_pending && {mailbox_signal}.b_valid &&
                 {mailbox_signal}.b_ready &&
                 {mailbox_signal}.b_id == post_reset_mailbox_write_id) begin
      post_reset_mailbox_write_pending <= 1'b0;
      post_reset_mailbox_write_seen <= 1'b1;
    end
  end

  initial begin
    void'($value$plusargs(\"SOCGEN_SEED=%d\", simulation_seed));
    void'($value$plusargs(\"SOCGEN_RANDOM_WAIT=%d\", memory_random_wait_enable));
    void'($value$plusargs(\"SOCGEN_RANDOM_WAIT_SEED=%d\", memory_random_wait_seed));
    void'($value$plusargs(\"SOCGEN_RANDOM_WAIT_MODE=%d\", memory_random_wait_mode));
{threshold_overrides}
    wait ({reset_deasserted});
    for (int unsigned cycle = 0; cycle < TbTimeoutCycles; cycle++) begin
      @(posedge {fabric_clock});
      if (finish_failure && finish_failure_reason == 1) begin
        $fatal(1, \"SOCGEN_PROJECT_BOOT_FAIL mailbox=%08x stage=%08x got=%08x expected=%08x\",
               {mailbox}, {mailbox_stage},
               {mailbox_got}, {mailbox_expected});
      end
      if ({mailbox} == TbPassValue &&
          (!socgen_runtime_reset_requested ||
           (socgen_runtime_reset_done && post_reset_mailbox_write_seen))) begin
        for (int unsigned drain = 0;
             drain < 4096 && (!fabric_idle || {outstanding});
             drain++) @(posedge {fabric_clock});
        if (finish_failure && finish_failure_reason == 2)
          $fatal(1, \"SOCGEN_PROJECT_BOOT_FAIL outstanding transaction after drain\");
        if (finish_failure && finish_failure_reason == 3)
          $fatal(1, \"SOCGEN_PROJECT_BOOT_FAIL observation uart=%0d irq=%0b/%0b/%0b\",
                 uart_start_count, saw_timer_irq, saw_software_irq, saw_external_irq);
        if (finish_failure && finish_failure_reason == 4)
          $fatal(1, \"SOCGEN_PROJECT_BOOT_FAIL fabric_idle=%0b id_errors=%0d active=%0d/%0d overlap=%0d interleave=%0d requests=%0d cdc_hwm=%0d wait_max=%0d\",
                 fabric_idle, memory_id_error_count, {active_cycles}, {active_rises},
                 {overlap_report}, {interleave_report}, {request_rises}, |master_cdc_high_water, memory_wait_max);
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
{success_reports}
        $display(\"SOCGEN_PROJECT_BOOT_PASS config={config} seed=%0d cycles=%0d uart=%0d irq=plic+software+timer mailbox=%08x transactions=%0d all_master_observer=1 id_errors=%0d active=%0d/%0d overlap=%0d interleave=%0d requests=%0d cdc_hwm=%0d wait_max=%0d runtime_reset=%0d/%0d restart_write=%0d\",
                 simulation_seed, cycle, uart_start_count, {mailbox}, {counters},
                 memory_id_error_count, {active_cycles}, {active_rises}, {overlap_report}, {interleave_report}, {request_rises},
                 |master_cdc_high_water, memory_wait_max,
                 socgen_runtime_reset_done, socgen_runtime_reset_requested,
                 post_reset_mailbox_write_seen);
        $finish;
      end
    end
    if ({mailbox} != 32'h{pass_value}) begin
{timeout_reports}
      $fatal(1, \"SOCGEN_PROJECT_BOOT_TIMEOUT cycles={timeout} mailbox=%08x stage=%08x got=%08x expected=%08x fabric_idle=%0b\",
             {mailbox}, {mailbox_stage},
             {mailbox_got}, {mailbox_expected}, fabric_idle);
    end
  end
endmodule
"""


def render(
    ir: dict,
    resolution: dict,
    contracts: dict,
    module_name: str,
    simulation_contract: dict,
    package_module: str,
) -> str:
    if dig(simulation_contract, "run", "mode") == "external_axi":
        return render_external_axi(ir, resolution, contracts, module_name, simulation_contract)
    domains = resolution["clock_domains"]
    providers = contracts["providers"]
    scalar_ports = simulation_contract["external_ports"]
    validate_scalar_ports(scalar_ports)

    external_targets = memory_targets(ir, simulation_contract)
    boot_target = dig(simulation_contract, "firmware", "boot_target")
    mailbox = mailbox_contract(ir, simulation_contract)
    timeout = dig(simulation_contract, "run", "timeout_cycles")
    default_seed = dig(simulation_contract, "run", "seed")
    cpu = resolution["cpu"]
    (domain_logic, reset_deasserted) = clock_reset_logic(simulation_contract)
    reset_trigger_logic = runtime_reset_trigger_logic(resolution, external_targets)
    driven_inputs, pin_logic = pin_connection_logic(simulation_contract)
    ordered_ports = sorted(scalar_ports, key=lambda port: port["name"])
    scalar_logic = [
        line
        for port in ordered_ports
        for line in scalar_port_logic(port, cpu, driven_inputs=driven_inputs)
    ]
    scalar_logic.extend(pin_logic)
    irq_widths = interrupt_widths(providers)
    target_logic = [
        line for target in external_targets for line in target_declarations(ir, target, boot_target)
    ]
    connections = domain_connections(domains) + [
        f".{port['name']}({port['name']})" for port in ordered_ports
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

    outstanding = outstanding_traffic(external_targets)
    counters = traffic_counters(external_targets)
    master_count = len(ir["masters"])
    target_count = len(ir["targets"])
    local_id_width = dig(ir, "fabric", "local_id_width")
    mailbox_target = next(
        (target for target in external_targets if target["name"] == mailbox_target_name), None
    )
    if mailbox_target is None:
        fail_emit(f"mailbox target {mailbox_target_name} is not an external AXI memory")
    mailbox_signal = f"target_{mailbox_target['name']}"
    target_id_width = dig(mailbox_target, "endpoint", "id_width")
    if target_id_width < local_id_width:
        fail_emit("target ID width is smaller than local ID width")
    uart_tx = dig(simulation_contract, "observers", "console", "tx_port")
    reference_domain = dig(simulation_contract, "run", "reference_clock_domain")
    fabric = domains[reference_domain]
    fabric_clock = fabric["clock_port"]
    fabric_reset = fabric["reset_port"]
    if fabric["reset_active"] == "high":
        fabric_deasserted = f"!{fabric_reset}"
    else:
        fabric_deasserted = fabric_reset
    return FIRMWARE_TESTBENCH.format(
        **activity_signals(scalar_ports, simulation_contract["run"]["require_special_activity"]),
        **master_signals(simulation_contract["master_expectations"]),
        module=module_name,
        package=package_module,
        domain_logic="\n".join(domain_logic),
        reset_trigger_logic="\n".join(reset_trigger_logic),
        scalar_logic="\n".join(scalar_logic),
        timer_irq_msb=irq_widths["timer"] - 1,
        software_irq_msb=irq_widths["software"] - 1,
        external_irq_msb=irq_widths["external"] - 1,
        master_msb=master_count - 1,
        target_msb=target_count - 1,
        default_seed=default_seed,
        target_id_msb=target_id_width - 1,
        target_logic="\n".join(target_logic),
        config=ir["config"],
        connections=",\n      ".join(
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
            ]
        ),
        memory_instances="\n".join(memory_instances),
        master_count=master_count,
        fabric_clock=fabric_clock,
        fabric_deasserted=fabric_deasserted,
        mailbox_signal=mailbox_signal,
        mailbox=mailbox["expression"],
        outstanding="1'b0" if not outstanding else outstanding,
        uart_tx=uart_tx,
        mailbox_address="%08x" % (mailbox["address"],),
        reset_deasserted=reset_deasserted,
        mailbox_stage=mailbox["stage_expression"],
        mailbox_got=mailbox["got_expression"],
        mailbox_expected=mailbox["expected_expression"],
        overlap_report="0",
        interleave_report="0",
        counters=" + ".join(counters),
        pass_value="%08x" % (mailbox["pass_value"],),
        timeout=timeout,
    )


def render_config_package(ir, simulation_contract, package_module):
    mailbox = dig(simulation_contract, "observers", "mailbox")
    return f"""// Generated simulation constants only. Checker behavior lives in sim/tb/socgen.
package {package_module};
  localparam int unsigned TbNumMasters = {len(ir["masters"])};
  localparam int unsigned TbNumTargets = {len(ir["targets"])};
  localparam int unsigned TbLocalIdWidth = {dig(ir, "fabric", "local_id_width")};
  localparam int unsigned TbTimeoutCycles = {dig(simulation_contract, "run", "timeout_cycles")};
  localparam int unsigned TbDefaultSeed = {dig(simulation_contract, "run", "seed")};
  localparam logic [31:0] TbPassValue = 32'h{mailbox["pass_value"]:08x};
  localparam logic [31:0] TbFailValue = 32'h{mailbox["fail_value"]:08x};
endpackage
"""


def repository_source(path):
    return stringify(
        os.path.relpath(Path(path), Path(absolute_path("../../../..", os.path.dirname(__file__))))
    )


def mailbox_contract(ir: dict, simulation_contract: dict) -> dict:
    contract = simulation_contract["observers"]["mailbox"]
    region = simulation_contract_module.mailbox_region(ir, contract)
    name = region["target"]
    target = next((entry for entry in ir["targets"] if entry["name"] == name), None)
    if target is None:
        fail_emit(f"mailbox target {name} is absent from resolved IR")
    word_bytes = target["endpoint"]["data_width"] // 8
    if contract["offset"] < 12:
        fail_emit("mailbox diagnostic words require at least 12 preceding bytes")
    return {
        "expression": memory_word_expression(name, word_bytes, contract["offset"]),
        "stage_expression": memory_word_expression(name, word_bytes, contract["stage_offset"]),
        "expected_expression": memory_word_expression(
            name, word_bytes, contract["expected_offset"]
        ),
        "got_expression": memory_word_expression(name, word_bytes, contract["got_offset"]),
        "pass_value": contract["pass_value"],
        "fail_value": contract["fail_value"],
        "address": region["start"] + contract["offset"],
    }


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
        signal = f"i_dut.i_provider.provider_{instance['island']}[{instance['local_index']}]"
        return f"({signal}.psel && {signal}.penable && !{signal}.pready)"

    apb_wait = [build_apb_wait(instance) for instance in apb_instances]
    lines = [
        "  assign socgen_runtime_reset_triggers[1] = fabric_idle;",
        f"""  assign socgen_runtime_reset_triggers[2] = {("1'b0" if not write_split else " || ".join(write_split))};""",
        f"""  assign socgen_runtime_reset_triggers[3] = {("1'b0" if not b_response else " || ".join(b_response))};""",
        f"""  assign socgen_runtime_reset_triggers[4] = {("1'b0" if not r_response else " || ".join(r_response))};""",
        f"""  assign socgen_runtime_reset_triggers[5] = {("1'b0" if not apb_wait else " || ".join(apb_wait))};""",
    ]
    if apb_instances:
        instance = lookup(apb_instances, 0)
        signal = f"i_dut.i_provider.provider_{instance['island']}[{instance['local_index']}]"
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
    return f"i_memory_{target_name}.i_memory.memory[{word}][{lane * 8} +: 32]"
