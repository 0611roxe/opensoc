// AXI4-Lite to a decoded APB4 peripheral island. The island is synchronous to
// clk_i; place apb_cdc_intf after this module for a separately clocked island.
module ocn_axi_lite_apb4_island #(
  parameter int unsigned NumTargets = 2,
  parameter int unsigned NumAddrRules = NumTargets,
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter bit PipelineRequest = 1'b0,
  parameter bit PipelineResponse = 1'b0,
  parameter type rule_t = axi_pkg::xbar_rule_32_t
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_LITE.Slave axi_lite,
  APB.Master apb_targets [NumTargets-1:0],
  input rule_t [NumAddrRules-1:0] addr_map_i
);
  logic [AddrWidth-1:0] paddr;
  logic [2:0] pprot;
  logic [NumTargets-1:0] pselx;
  logic penable;
  logic pwrite;
  logic [DataWidth-1:0] pwdata;
  logic [DataWidth/8-1:0] pstrb;
  logic [NumTargets-1:0] pready;
  logic [NumTargets-1:0][DataWidth-1:0] prdata;
  logic [NumTargets-1:0] pslverr;
  AXI_LITE #(.AXI_ADDR_WIDTH(AddrWidth), .AXI_DATA_WIDTH(DataWidth)) filtered_axi_lite ();

  ocn_axi_lite_zero_strobe_filter #(
    .AddrWidth(AddrWidth), .DataWidth(DataWidth)
  ) i_zero_strobe_filter (
    .clk_i(clk_i), .rst_ni(rst_ni), .upstream(axi_lite), .downstream(filtered_axi_lite)
  );

  axi_lite_to_apb_intf #(
    .NoApbSlaves(NumTargets),
    .NoRules(NumAddrRules),
    .AddrWidth(AddrWidth),
    .DataWidth(DataWidth),
    .PipelineRequest(PipelineRequest),
    .PipelineResponse(PipelineResponse),
    .rule_t(rule_t)
  ) i_axi_lite_to_apb (
    .clk_i(clk_i),
    .rst_ni(rst_ni),
    .slv(filtered_axi_lite),
    .paddr_o(paddr),
    .pprot_o(pprot),
    .pselx_o(pselx),
    .penable_o(penable),
    .pwrite_o(pwrite),
    .pwdata_o(pwdata),
    .pstrb_o(pstrb),
    .pready_i(pready),
    .prdata_i(prdata),
    .pslverr_i(pslverr),
    .addr_map_i(addr_map_i)
  );

  for (genvar target = 0; target < NumTargets; target++) begin : gen_apb_target
    assign apb_targets[target].paddr = paddr;
    assign apb_targets[target].pprot = pprot;
    assign apb_targets[target].psel = pselx[target];
    assign apb_targets[target].penable = penable;
    assign apb_targets[target].pwrite = pwrite;
    assign apb_targets[target].pwdata = pwdata;
    assign apb_targets[target].pstrb = pstrb;
    assign pready[target] = apb_targets[target].pready;
    assign prdata[target] = apb_targets[target].prdata;
    assign pslverr[target] = apb_targets[target].pslverr;
  end
endmodule
