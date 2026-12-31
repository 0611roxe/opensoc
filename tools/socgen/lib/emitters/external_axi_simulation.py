"""Render a project testbench and traffic driver for an external AXI initiator."""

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
from socgen.lib.support import (
    difference,
    dig,
    flat_map_values,
    has_value,
    sorted_entries,
    stringify,
)

EXTERNAL_AXI_TESTBENCH = """`timescale 1ns/1ps
`ifndef SOCGEN_PROJECT_FIRMWARE_MEM
`define SOCGEN_PROJECT_FIRMWARE_MEM ""
`endif
// Generated schema-2 external AXI transaction harness. Do not edit.
module {module};
  import axi_pkg::*;
{domain_logic}
  assign socgen_runtime_reset_triggers = \'0;
{scalar_logic}
  logic [{timer_irq_msb}:0] timer_irq;
  logic [{software_irq_msb}:0] software_irq;
  logic [{external_irq_msb}:0] external_irq;
  logic memory_error_enable;
  logic [31:0] memory_error_address, memory_error_mask;
  logic driver_done, driver_pass;
  int unsigned driver_checks, driver_b_stalls, driver_r_stalls;
  int unsigned simulation_seed = {default_seed};
  AXI_BUS #(.AXI_ADDR_WIDTH({address_width}),
            .AXI_DATA_WIDTH({data_width}),
            .AXI_ID_WIDTH({id_width}), .AXI_USER_WIDTH(1)) master_core ();
{target_logic}

  socgen_{config}_design_top i_dut (
    {connections}
  );
{memory_instances}

  {driver} i_driver (
    .clk_i({fabric_clock}), .rst_ni({fabric_reset_ni}), .axi(master_core),
    .error_enable_o(memory_error_enable), .error_address_o(memory_error_address),
    .error_mask_o(memory_error_mask), .done_o(driver_done), .pass_o(driver_pass),
    .checked_transactions_o(driver_checks), .b_stall_cycles_o(driver_b_stalls),
    .r_stall_cycles_o(driver_r_stalls)
  );

  initial begin
    void\'($value$plusargs("SOCGEN_SEED=%d", simulation_seed));
    wait ({reset_deasserted});
    for (int unsigned cycle = 0; cycle < {timeout}; cycle++) begin
      @(posedge {fabric_clock});
      if (driver_done) begin
        repeat (32) @(posedge {fabric_clock});
        if (!driver_pass)
          $fatal(1, "SOCGEN_EXTERNAL_AXI_FAIL checks=%0d", driver_checks);
        if ({outstanding})
          $fatal(1, "SOCGEN_EXTERNAL_AXI_FAIL outstanding transaction after drain");
        $display("SOCGEN_EXTERNAL_AXI_PASS config={config} seed=%0d cycles=%0d checked=%0d b_stall=%0d r_stall=%0d transactions=%0d error_response=recoverable_bus_error decerr_checks=2 recovery_okay=2",
                 simulation_seed, cycle, driver_checks, driver_b_stalls, driver_r_stalls,
                 {counters});
        $finish;
      end
    end
    if (!driver_done)
      $fatal(1, "SOCGEN_EXTERNAL_AXI_FAIL timeout cycles={timeout} checked=%0d", driver_checks);
  end
endmodule
"""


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

    external_targets = memory_targets(ir, simulation_contract)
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

    outstanding = outstanding_traffic(external_targets, external_master=True)
    counters = traffic_counters(external_targets)
    reference_domain = dig(simulation_contract, "run", "reference_clock_domain")
    fabric = domains[reference_domain]
    fabric_clock = fabric["clock_port"]
    fabric_reset = fabric["reset_port"]
    if fabric["reset_active"] == "high":
        fabric_reset_ni = f"~{stringify(fabric_reset)}"
    else:
        fabric_reset_ni = fabric_reset
    driver_module = f"socgen_{ir['config']}_external_axi_driver"
    top = EXTERNAL_AXI_TESTBENCH.format(
        module=stringify(module_name),
        domain_logic="\n".join(map(stringify, domain_logic)),
        scalar_logic="\n".join(map(stringify, scalar_logic)),
        timer_irq_msb=stringify(irq_widths["timer"] - 1),
        software_irq_msb=stringify(irq_widths["software"] - 1),
        external_irq_msb=stringify(irq_widths["external"] - 1),
        default_seed=stringify(default_seed),
        address_width=stringify(endpoint["address_width"]),
        data_width=stringify(endpoint["data_width"]),
        id_width=stringify(endpoint["id_width"]),
        target_logic="\n".join(map(stringify, target_logic)),
        config=stringify(ir["config"]),
        connections=",\n      ".join(map(stringify, connections)),
        memory_instances="\n".join(map(stringify, memory_instances)),
        driver=stringify(driver_module),
        fabric_clock=stringify(fabric_clock),
        fabric_reset_ni=stringify(fabric_reset_ni),
        reset_deasserted=stringify(reset_deasserted),
        timeout=stringify(timeout),
        outstanding=stringify(outstanding),
        counters=" + ".join(map(stringify, counters)),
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
