// One APB4 peripheral island in a dedicated clock domain. Both reset inputs
// are POR resets: they must assert simultaneously; releases are local-clock
// synchronized by the integration reset controller.
module ocn_axi_lite_apb4_cdc_island #(
  parameter int unsigned NumAddrRules = 1,
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned CdcLogDepth = 1,
  parameter type rule_t = axi_pkg::xbar_rule_32_t
) (
  input logic fabric_clk_i,
  input logic fabric_rst_ni,
  AXI_LITE.Slave axi_lite,
  input logic periph_clk_i,
  input logic periph_rst_ni,
  APB.Master apb_target,
  input rule_t [NumAddrRules-1:0] addr_map_i
);
  APB #(.ADDR_WIDTH(AddrWidth), .DATA_WIDTH(DataWidth)) apb_src [0:0] ();

  ocn_axi_lite_apb4_island #(
    .NumTargets(1), .NumAddrRules(NumAddrRules), .AddrWidth(AddrWidth),
    .DataWidth(DataWidth), .rule_t(rule_t)
  ) i_apb4_island (
    .clk_i(fabric_clk_i), .rst_ni(fabric_rst_ni), .axi_lite(axi_lite),
    .apb_targets(apb_src), .addr_map_i(addr_map_i)
  );
  apb_cdc_intf #(
    .APB_ADDR_WIDTH(AddrWidth), .APB_DATA_WIDTH(DataWidth), .LOG_DEPTH(CdcLogDepth)
  ) i_apb_cdc (
    .src_pclk_i(fabric_clk_i), .src_preset_ni(fabric_rst_ni), .src(apb_src[0]),
    .dst_pclk_i(periph_clk_i), .dst_preset_ni(periph_rst_ni), .dst(apb_target)
  );
endmodule
