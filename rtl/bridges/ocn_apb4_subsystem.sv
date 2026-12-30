// Decoded APB4 local subsystem.  It is placed after an AXI-Lite/APB CDC
// boundary so all slaves in this array share clk_i/rst_ni.  The global AXI
// map remains authoritative for DECERR; a local miss is a configuration
// fault and completes as APB PSLVERR without asserting any slave PSEL.
module ocn_apb4_subsystem #(
  parameter int unsigned NumTargets = 1,
  parameter int unsigned NumAddrRules = NumTargets,
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned TimeoutCycles = 0,
  // Disabled by default: statistics-only timeout preserves legacy APB
  // behavior. When enabled, finish the upstream access with PSLVERR and
  // isolate the selected target after the timeout threshold.
  parameter bit AbortOnTimeout = 1'b0,
  parameter type rule_t = axi_pkg::xbar_rule_32_t
) (
  input logic clk_i,
  input logic rst_ni,
  input logic counter_clear_i,
  APB.Slave apb_upstream,
  APB.Master apb_targets [NumTargets-1:0],
  input rule_t [NumAddrRules-1:0] addr_map_i,
  output logic [NumTargets-1:0][31:0] request_count_o,
  output logic [NumTargets-1:0][31:0] error_count_o,
  output logic [31:0] local_miss_count_o,
  output logic [31:0] timeout_count_o
);
  logic [NumTargets-1:0] selected_onehot;
  logic selected_valid;
  int unsigned selected_index;
  logic transfer_complete;
  logic [NumTargets-1:0] target_pready;
  logic [NumTargets-1:0][DataWidth-1:0] target_prdata;
  logic [NumTargets-1:0] target_pslverr;
  logic [31:0] timeout_wait_q;
  logic timeout_reported_q;
  logic timeout_abort_q;

  for (genvar target = 0; target < NumTargets; target++) begin : gen_target_wiring
    assign apb_targets[target].paddr = apb_upstream.paddr;
    assign apb_targets[target].pprot = apb_upstream.pprot;
    assign apb_targets[target].psel = apb_upstream.psel && selected_onehot[target] && !timeout_abort_q;
    assign apb_targets[target].penable = apb_upstream.penable;
    assign apb_targets[target].pwrite = apb_upstream.pwrite;
    assign apb_targets[target].pwdata = apb_upstream.pwdata;
    assign apb_targets[target].pstrb = apb_upstream.pstrb;
    assign target_pready[target] = apb_targets[target].pready;
    assign target_prdata[target] = apb_targets[target].prdata;
    assign target_pslverr[target] = apb_targets[target].pslverr;
  end

  always_comb begin
    selected_valid = 1'b0;
    selected_index = 0;
    // Later rules win, matching the PULP decoder priority convention.
    for (int unsigned rule = 0; rule < NumAddrRules; rule++) begin
      if ((apb_upstream.paddr >= addr_map_i[rule].start_addr) &&
          (apb_upstream.paddr < addr_map_i[rule].end_addr) &&
          (addr_map_i[rule].idx < NumTargets)) begin
        selected_valid = 1'b1;
        selected_index = addr_map_i[rule].idx;
      end
    end
    selected_onehot = '0;
    if (selected_valid) selected_onehot[selected_index] = 1'b1;

    apb_upstream.pready = !apb_upstream.psel;
    apb_upstream.prdata = '0;
    apb_upstream.pslverr = 1'b0;
    for (int unsigned target = 0; target < NumTargets; target++) begin
      if (selected_onehot[target] && !timeout_abort_q) begin
        apb_upstream.pready = target_pready[target];
        apb_upstream.prdata = target_prdata[target];
        apb_upstream.pslverr = target_pslverr[target];
      end
    end
    if (timeout_abort_q) begin
      apb_upstream.pready = apb_upstream.penable;
      apb_upstream.prdata = '0;
      apb_upstream.pslverr = apb_upstream.penable;
    end
    if (apb_upstream.psel && !selected_valid) begin
      apb_upstream.pready = apb_upstream.penable;
      apb_upstream.prdata = '0;
      apb_upstream.pslverr = apb_upstream.penable;
    end
  end

  assign transfer_complete = apb_upstream.psel && apb_upstream.penable && apb_upstream.pready;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      request_count_o <= '0;
      error_count_o <= '0;
      local_miss_count_o <= '0;
      timeout_count_o <= '0;
      timeout_wait_q <= '0;
      timeout_reported_q <= 1'b0;
      timeout_abort_q <= 1'b0;
    end else if (counter_clear_i) begin
      request_count_o <= '0;
      error_count_o <= '0;
      local_miss_count_o <= '0;
      timeout_count_o <= '0;
      timeout_wait_q <= '0;
      timeout_reported_q <= 1'b0;
      timeout_abort_q <= 1'b0;
    end else begin
      if (apb_upstream.psel && apb_upstream.penable && !apb_upstream.pready && (TimeoutCycles != 0)) begin
        if (timeout_wait_q < TimeoutCycles) timeout_wait_q <= timeout_wait_q + 1'b1;
        if ((timeout_wait_q >= TimeoutCycles - 1) && !timeout_reported_q) begin
          timeout_count_o <= timeout_count_o + 1'b1;
          timeout_reported_q <= 1'b1;
          if (AbortOnTimeout) timeout_abort_q <= 1'b1;
        end
      end else begin
        timeout_wait_q <= '0;
        timeout_reported_q <= 1'b0;
      end
      if (timeout_abort_q && !apb_upstream.psel) timeout_abort_q <= 1'b0;
      if (transfer_complete) begin
        if (selected_valid && !timeout_abort_q) begin
          request_count_o[selected_index] <= request_count_o[selected_index] + 1'b1;
          if (apb_upstream.pslverr)
            error_count_o[selected_index] <= error_count_o[selected_index] + 1'b1;
        end else begin
          local_miss_count_o <= local_miss_count_o + 1'b1;
        end
      end
    end
  end

`ifndef SYNTHESIS
  initial begin : check_addr_map
    for (int unsigned left = 0; left < NumAddrRules; left++) begin
      if (addr_map_i[left].idx >= NumTargets)
        $fatal(1, "APB4 local rule %0d target index is invalid", left);
      for (int unsigned right = left + 1; right < NumAddrRules; right++) begin
        if ((addr_map_i[left].start_addr < addr_map_i[right].end_addr) &&
            (addr_map_i[right].start_addr < addr_map_i[left].end_addr))
          $fatal(1, "APB4 local address rules %0d and %0d overlap", left, right);
      end
    end
  end

  always_ff @(posedge clk_i) begin
    if (rst_ni && !$onehot0(selected_onehot))
      $fatal(1, "APB4 local decoder drove multiple PSEL lines");
  end
`endif
endmodule
