// Full AXI-Lite to APB4 multi-slave island.  The first APB bridge deliberately
// has one broad island rule; individual peripheral selection happens only
// after the complete APB request/response CDC boundary.
module ocn_axi_lite_apb4_multislave_cdc_island #(
  parameter int unsigned NumTargets = 1,
  parameter int unsigned NumAddrRules = NumTargets,
  parameter int unsigned NumIslandAddrRules = 1,
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned CdcLogDepth = 1,
  parameter int unsigned TimeoutCycles = 0,
  parameter bit AbortOnTimeout = 1'b0,
  parameter type rule_t = axi_pkg::xbar_rule_32_t
) (
  input logic fabric_clk_i,
  input logic fabric_rst_ni,
  AXI_LITE.Slave axi_lite,
  input logic periph_clk_i,
  input logic periph_rst_ni,
  input logic counter_clear_i,
  APB.Master apb_targets [NumTargets-1:0],
  input rule_t [NumIslandAddrRules-1:0] island_addr_map_i,
  input rule_t [NumAddrRules-1:0] local_addr_map_i,
  output logic [NumTargets-1:0][31:0] request_count_o,
  output logic [NumTargets-1:0][31:0] error_count_o,
  output logic [31:0] local_miss_count_o,
  output logic [31:0] timeout_count_o
);
  APB #(.ADDR_WIDTH(AddrWidth), .DATA_WIDTH(DataWidth)) apb_cdc_dst ();

  ocn_axi_lite_apb4_cdc_island #(
    .NumAddrRules(NumIslandAddrRules), .AddrWidth(AddrWidth), .DataWidth(DataWidth),
    .CdcLogDepth(CdcLogDepth), .rule_t(rule_t)
  ) i_cdc (
    .fabric_clk_i, .fabric_rst_ni, .axi_lite, .periph_clk_i, .periph_rst_ni,
    .apb_target(apb_cdc_dst), .addr_map_i(island_addr_map_i)
  );

  ocn_apb4_subsystem #(
    .NumTargets(NumTargets), .NumAddrRules(NumAddrRules), .AddrWidth(AddrWidth),
    .DataWidth(DataWidth), .TimeoutCycles(TimeoutCycles), .AbortOnTimeout(AbortOnTimeout), .rule_t(rule_t)
  ) i_local (
    .clk_i(periph_clk_i), .rst_ni(periph_rst_ni), .counter_clear_i,
    .apb_upstream(apb_cdc_dst), .apb_targets, .addr_map_i(local_addr_map_i),
    .request_count_o, .error_count_o, .local_miss_count_o, .timeout_count_o
  );
endmodule
