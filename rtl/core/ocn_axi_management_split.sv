// Diverts one statically authorized AXI ingress to the configuration CSR
// before the data fabric. The management branch has its own CDC and protocol
// conversion path, so data-fabric quiesce, ACL, and QoS cannot self-lock it.
module ocn_axi_management_split #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 64,
  parameter int unsigned IdWidth = 5,
  parameter int unsigned UserWidth = 1,
  parameter int unsigned CfgAddrWidth = ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH,
  parameter int unsigned CdcLogDepth = 2,
  parameter int unsigned CdcSyncStages = 2,
  parameter int unsigned MaxTransactions = 8,
  parameter bit NarrowReadDuplicateLanes = 1'b0,
  parameter logic [AddrWidth-1:0] ManagementBase = 32'h1000_0000,
  parameter logic [AddrWidth-1:0] ManagementEnd = 32'h1000_2000
) (
  input logic source_clk_i,
  input logic source_rst_ni,
  input logic cfg_clk_i,
  input logic cfg_rst_ni,
  AXI_BUS.Slave axi_in,
  AXI_BUS.Master data_axi,
  output logic [CfgAddrWidth-1:0] cfg_awaddr_o,
  output logic cfg_awvalid_o,
  input logic cfg_awready_i,
  output logic [31:0] cfg_wdata_o,
  output logic [3:0] cfg_wstrb_o,
  output logic cfg_wvalid_o,
  input logic cfg_wready_i,
  input logic [1:0] cfg_bresp_i,
  input logic cfg_bvalid_i,
  output logic cfg_bready_o,
  output logic [CfgAddrWidth-1:0] cfg_araddr_o,
  output logic cfg_arvalid_o,
  input logic cfg_arready_i,
  input logic [31:0] cfg_rdata_i,
  input logic [1:0] cfg_rresp_i,
  input logic cfg_rvalid_i,
  output logic cfg_rready_o
);
  logic aw_management, ar_management;
  AXI_BUS #(.AXI_ADDR_WIDTH(AddrWidth), .AXI_DATA_WIDTH(DataWidth),
            .AXI_ID_WIDTH(IdWidth), .AXI_USER_WIDTH(UserWidth)) split_axi [1:0] ();
  AXI_BUS #(.AXI_ADDR_WIDTH(AddrWidth), .AXI_DATA_WIDTH(DataWidth),
            .AXI_ID_WIDTH(IdWidth), .AXI_USER_WIDTH(UserWidth)) management_cfg_axi ();
  AXI_BUS #(.AXI_ADDR_WIDTH(AddrWidth), .AXI_DATA_WIDTH(32),
            .AXI_ID_WIDTH(IdWidth), .AXI_USER_WIDTH(UserWidth)) management_axi32 ();
  AXI_LITE #(.AXI_ADDR_WIDTH(AddrWidth), .AXI_DATA_WIDTH(32)) management_lite ();

  initial begin
    if ((DataWidth != 32) && (DataWidth != 64))
      $fatal(1, "ocn_axi_management_split DataWidth must be 32 or 64");
    if ((ManagementBase >= ManagementEnd) ||
        ((ManagementBase & ((1 << CfgAddrWidth) - 1)) != 0) ||
        ((ManagementEnd - ManagementBase) != (1 << CfgAddrWidth)))
      $fatal(1, "ocn_axi_management_split management window must be one aligned CSR aperture");
  end

  assign aw_management = (axi_in.aw_addr >= ManagementBase) && (axi_in.aw_addr < ManagementEnd);
  assign ar_management = (axi_in.ar_addr >= ManagementBase) && (axi_in.ar_addr < ManagementEnd);

  axi_demux_intf #(
    .AXI_ID_WIDTH(IdWidth), .AXI_ADDR_WIDTH(AddrWidth), .AXI_DATA_WIDTH(DataWidth),
    .AXI_USER_WIDTH(UserWidth), .NO_MST_PORTS(2), .MAX_TRANS(MaxTransactions),
    .ATOP_SUPPORT(1'b1), .UNIQUE_IDS(1'b0)
  ) i_ingress_split (
    .clk_i(source_clk_i), .rst_ni(source_rst_ni), .test_i(1'b0),
    .slv_aw_select_i(aw_management), .slv_ar_select_i(ar_management),
    .slv(axi_in), .mst(split_axi)
  );

  `AXI_ASSIGN(data_axi, split_axi[0])

  ocn_axi_ingress_cdc #(
    .AddrWidth(AddrWidth), .DataWidth(DataWidth), .IdWidth(IdWidth),
    .UserWidth(UserWidth), .LogDepth(CdcLogDepth), .SyncStages(CdcSyncStages)
  ) i_cfg_cdc (
    .src_clk_i(source_clk_i), .src_rst_ni(source_rst_ni), .src_axi(split_axi[1]),
    .fabric_clk_i(cfg_clk_i), .fabric_rst_ni(cfg_rst_ni), .fabric_axi(management_cfg_axi),
    .counter_clear_i(1'b0), .command_fifo_hwm_o(), .source_wait_cycles_o(),
    .destination_command_wait_cycles_o(), .destination_response_wait_cycles_o(),
    .destination_clock_active_o(), .destination_clear_pending_o(), .overflow_sticky_o()
  );

  if (DataWidth == 64) begin : gen_downsize
    ocn_axi_width_downsizer_64_to_32 #(
      .AddrWidth(AddrWidth), .IdWidth(IdWidth), .UserWidth(UserWidth),
      .NarrowReadDuplicateLanes(NarrowReadDuplicateLanes)
    ) i_cfg_downsize (
      .clk_i(cfg_clk_i), .rst_ni(cfg_rst_ni),
      .axi64(management_cfg_axi), .axi32(management_axi32)
    );
  end else begin : gen_direct32
    `AXI_ASSIGN(management_axi32, management_cfg_axi)
  end

  ocn_axi_to_axi_lite_single #(
    .AddrWidth(AddrWidth), .DataWidth(32), .IdWidth(IdWidth),
    .EnforceBurstRange(1'b1), .TargetStartAddr(ManagementBase), .TargetEndAddr(ManagementEnd)
  ) i_cfg_lite (
    .clk_i(cfg_clk_i), .rst_ni(cfg_rst_ni), .counter_clear_i(1'b0),
    .axi(management_axi32), .axi_lite(management_lite),
    .input_transaction_count_o(), .input_beat_count_o(),
    .output_transaction_count_o(), .output_beat_count_o(), .bridge_wait_cycles_o(),
    .error_count_o(), .first_error_beat_o(), .recovery_max_cycles_o(),
    .bridge_outstanding_o(), .bridge_outstanding_hwm_o(),
    .bridge_outstanding_cycles_o(), .overflow_sticky_o()
  );

  assign cfg_awaddr_o = management_lite.aw_addr[CfgAddrWidth-1:0];
  assign cfg_awvalid_o = management_lite.aw_valid;
  assign management_lite.aw_ready = cfg_awready_i;
  assign cfg_wdata_o = management_lite.w_data;
  assign cfg_wstrb_o = management_lite.w_strb;
  assign cfg_wvalid_o = management_lite.w_valid;
  assign management_lite.w_ready = cfg_wready_i;
  assign management_lite.b_resp = cfg_bresp_i;
  assign management_lite.b_valid = cfg_bvalid_i;
  assign cfg_bready_o = management_lite.b_ready;
  assign cfg_araddr_o = management_lite.ar_addr[CfgAddrWidth-1:0];
  assign cfg_arvalid_o = management_lite.ar_valid;
  assign management_lite.ar_ready = cfg_arready_i;
  assign management_lite.r_data = cfg_rdata_i;
  assign management_lite.r_resp = cfg_rresp_i;
  assign management_lite.r_valid = cfg_rvalid_i;
  assign cfg_rready_o = management_lite.r_ready;
endmodule
