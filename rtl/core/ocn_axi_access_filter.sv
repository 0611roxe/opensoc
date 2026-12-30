`include "axi/assign.svh"

// Enforces one master's active ACL before the shared xbar. Port zero carries
// permitted traffic; port one is a transaction-aware local DECERR responder.
module ocn_axi_access_filter #(
  parameter int unsigned NumMasters = 3,
  parameter int unsigned NumRegions = 7,
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned IdWidth = 4,
  parameter int unsigned UserWidth = 1,
  parameter int unsigned MaxTransactions = 4,
  parameter bit SpillW = 1'b0,
  parameter bit SpillB = 1'b1,
  parameter bit SpillR = 1'b1,
  parameter int unsigned TargetIdxWidth = (NumRegions > 1) ? $clog2(NumRegions) : 1,
  parameter int unsigned MasterIdxWidth = (NumMasters > 1) ? $clog2(NumMasters) : 1
) (
  input logic clk_i,
  input logic rst_ni,
  input logic [MasterIdxWidth-1:0] master_idx_i,
  AXI_BUS.Slave upstream_axi,
  AXI_BUS.Master downstream_axi,
  input logic [NumRegions-1:0][AddrWidth-1:0] region_start_i,
  input logic [NumRegions-1:0][AddrWidth-1:0] region_end_i,
  input logic [NumRegions-1:0][TargetIdxWidth-1:0] region_target_i,
  input logic [NumMasters-1:0][NumRegions-1:0] acl_mask_i,
  output logic aw_decode_error_o,
  output logic aw_access_error_o,
  output logic ar_decode_error_o,
  output logic ar_access_error_o
);
  logic aw_allowed;
  logic ar_allowed;
  logic [TargetIdxWidth-1:0] unused_aw_target;
  logic [TargetIdxWidth-1:0] unused_ar_target;
  logic [0:0] aw_select;
  logic [0:0] ar_select;
`ifdef OCN_DIAG_ACL_SPILL_W
  localparam bit EffectiveSpillW = `OCN_DIAG_ACL_SPILL_W;
`else
  localparam bit EffectiveSpillW = SpillW;
`endif
`ifdef OCN_DIAG_ACL_SPILL_B
  localparam bit EffectiveSpillB = `OCN_DIAG_ACL_SPILL_B;
`else
  localparam bit EffectiveSpillB = SpillB;
`endif
`ifdef OCN_DIAG_ACL_SPILL_R
  localparam bit EffectiveSpillR = `OCN_DIAG_ACL_SPILL_R;
`else
  localparam bit EffectiveSpillR = SpillR;
`endif
  AXI_BUS #(
    .AXI_ADDR_WIDTH(AddrWidth), .AXI_DATA_WIDTH(DataWidth),
    .AXI_ID_WIDTH(IdWidth), .AXI_USER_WIDTH(UserWidth)
  ) filtered_ports [1:0] ();

  ocn_acl_region_policy #(
    .NumMasters(NumMasters), .NumRegions(NumRegions), .AddrWidth(AddrWidth),
    .TargetIdxWidth(TargetIdxWidth), .MasterIdxWidth(MasterIdxWidth)
  ) i_aw_policy (
    .master_idx_i(master_idx_i), .addr_i(upstream_axi.aw_addr),
    .region_start_i(region_start_i), .region_end_i(region_end_i),
    .region_target_i(region_target_i), .acl_mask_i(acl_mask_i),
    .decode_hit_o(), .access_allowed_o(aw_allowed),
    .decode_error_o(aw_decode_error_o), .access_error_o(aw_access_error_o),
    .target_idx_o(unused_aw_target)
  );
  ocn_acl_region_policy #(
    .NumMasters(NumMasters), .NumRegions(NumRegions), .AddrWidth(AddrWidth),
    .TargetIdxWidth(TargetIdxWidth), .MasterIdxWidth(MasterIdxWidth)
  ) i_ar_policy (
    .master_idx_i(master_idx_i), .addr_i(upstream_axi.ar_addr),
    .region_start_i(region_start_i), .region_end_i(region_end_i),
    .region_target_i(region_target_i), .acl_mask_i(acl_mask_i),
    .decode_hit_o(), .access_allowed_o(ar_allowed),
    .decode_error_o(ar_decode_error_o), .access_error_o(ar_access_error_o),
    .target_idx_o(unused_ar_target)
  );

  assign aw_select = aw_allowed ? 1'd0 : 1'd1;
  assign ar_select = ar_allowed ? 1'd0 : 1'd1;

  axi_demux_intf #(
    .AXI_ID_WIDTH(IdWidth), .AXI_ADDR_WIDTH(AddrWidth),
    .AXI_DATA_WIDTH(DataWidth), .AXI_USER_WIDTH(UserWidth),
    .NO_MST_PORTS(2), .MAX_TRANS(MaxTransactions), .ATOP_SUPPORT(1'b0),
    .UNIQUE_IDS(1'b0),
    // The downstream shared xbar cuts AW/AR.  Cut both response channels here:
    // CVA6's write-through scheduler can couple B and R acceptance through the
    // request issue path, while spilling W creates excessive XSim initialization
    // work in a full peripheral composition.  B/R spill preserves one transfer
    // per cycle throughput without adding state to the W path.
    .SPILL_W(EffectiveSpillW), .SPILL_B(EffectiveSpillB),
    .SPILL_R(EffectiveSpillR)
  ) i_axi_demux (
    .clk_i(clk_i), .rst_ni(rst_ni), .test_i(1'b0),
    .slv_aw_select_i(aw_select), .slv_ar_select_i(ar_select),
    .slv(upstream_axi), .mst(filtered_ports)
  );

  `AXI_ASSIGN(downstream_axi, filtered_ports[0])

  ocn_axi_err_slv #(
    .IdWidth(IdWidth), .AddrWidth(AddrWidth), .DataWidth(DataWidth),
    .UserWidth(UserWidth), .MaxTransactions(MaxTransactions)
  ) i_error_responder (
    .clk_i(clk_i), .rst_ni(rst_ni), .axi(filtered_ports[1])
  );
endmodule
