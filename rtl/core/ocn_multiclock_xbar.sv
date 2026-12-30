// Multi-master AXI4 fabric with one asynchronous ingress FIFO per initiator.
// All arbitration and address decoding occur in fabric_clk_i.
module ocn_multiclock_xbar #(
  parameter int unsigned NumMasters = 3,
  parameter int unsigned NumTargets = 7,
  parameter int unsigned NumAddrRules = NumTargets,
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter int unsigned MasterIdWidth = 4,
  parameter int unsigned UserWidth = 1,
  parameter int unsigned NumRegions = NumAddrRules,
  parameter int unsigned CdcLogDepth = 2,
  parameter int unsigned CdcSyncStages = 2,
  parameter int unsigned MaxMasterTransactions = 8,
  parameter int unsigned MaxTargetTransactions = 4,
  parameter bit BypassIngressCdc = 1'b0,
  parameter bit EnableQos = 1'b0,
  parameter type rule_t = axi_pkg::xbar_rule_32_t
) (
  input logic [NumMasters-1:0] master_clk_i,
  input logic [NumMasters-1:0] master_rst_ni,
  AXI_BUS.Slave masters [NumMasters-1:0],
  input logic fabric_clk_i,
  input logic fabric_rst_ni,
  AXI_BUS.Master targets [NumTargets-1:0],
  input rule_t [NumAddrRules-1:0] addr_map_i,
  input logic [NumRegions-1:0][AddrWidth-1:0] region_start_i,
  input logic [NumRegions-1:0][AddrWidth-1:0] region_end_i,
  input logic [NumRegions-1:0][((NumTargets > 1) ? $clog2(NumTargets) : 1)-1:0] region_target_i,
  input logic [NumMasters-1:0][NumRegions-1:0] acl_mask_i,
  input logic [NumMasters-1:0][31:0] qos_source_cfg_i,
  input logic [NumTargets-1:0][31:0] qos_target_cfg_i,
  input logic [NumTargets-1:0][31:0] qos_aging_cfg_i,
  input logic telemetry_clear_i,
  output logic [NumMasters-1:0][31:0] master_accepted_count_o,
  output logic [NumMasters-1:0][31:0] master_completed_count_o,
  output logic [NumMasters-1:0][31:0] master_outstanding_o,
  output logic [NumMasters-1:0][31:0] master_outstanding_hwm_o,
  output logic [NumMasters-1:0][31:0] master_outstanding_cycles_o,
  output logic [NumMasters-1:0][31:0] master_command_stall_cycles_o,
  output logic [NumMasters-1:0][31:0] master_response_stall_cycles_o,
  output logic [NumMasters-1:0] master_overflow_status_o,
  output logic [NumMasters-1:0][31:0] master_command_wait_cycles_o,
  output logic [NumMasters-1:0][31:0] master_command_wait_max_o,
  output logic [NumMasters-1:0][31:0] master_max_service_gap_o,
  output logic [NumMasters-1:0][31:0] master_response_error_count_o,
  output logic [NumMasters-1:0][7:0][31:0] master_command_wait_histogram_o,
  output logic [NumTargets-1:0][31:0] target_accepted_count_o,
  output logic [NumTargets-1:0][31:0] target_completed_count_o,
  output logic [NumTargets-1:0][31:0] target_outstanding_o,
  output logic [NumTargets-1:0][31:0] target_outstanding_hwm_o,
  output logic [NumTargets-1:0][31:0] target_outstanding_cycles_o,
  output logic [NumTargets-1:0][31:0] target_command_stall_cycles_o,
  output logic [NumTargets-1:0][31:0] target_response_stall_cycles_o,
  output logic [NumTargets-1:0] target_overflow_status_o,
  output logic [NumTargets-1:0][31:0] target_command_wait_cycles_o,
  output logic [NumTargets-1:0][31:0] target_command_wait_max_o,
  output logic [NumTargets-1:0][31:0] target_max_service_gap_o,
  output logic [NumTargets-1:0][7:0][31:0] target_command_wait_histogram_o,
  output logic [NumTargets-1:0][31:0] qos_grant_count_o,
  output logic [NumTargets-1:0][31:0] qos_max_service_gap_o,
  output logic [NumTargets-1:0][31:0] qos_max_age_o,
  output logic [NumMasters-1:0][31:0] qos_promotion_count_o,
  output logic [NumMasters-1:0][31:0] qos_budget_blocked_cycles_o
);
  localparam int unsigned MasterIdxWidth = (NumMasters > 1) ? $clog2(NumMasters) : 1;
  localparam int unsigned TargetIdxWidth = (NumTargets > 1) ? $clog2(NumTargets) : 1;
  AXI_BUS #(
    .AXI_ADDR_WIDTH(AddrWidth),
    .AXI_DATA_WIDTH(DataWidth),
    .AXI_ID_WIDTH(MasterIdWidth),
    .AXI_USER_WIDTH(UserWidth)
  ) fabric_masters [NumMasters-1:0] ();
  AXI_BUS #(
    .AXI_ADDR_WIDTH(AddrWidth),
    .AXI_DATA_WIDTH(DataWidth),
    .AXI_ID_WIDTH(MasterIdWidth),
    .AXI_USER_WIDTH(UserWidth)
  ) authorized_masters [NumMasters-1:0] ();
  AXI_BUS #(
    .AXI_ADDR_WIDTH(AddrWidth), .AXI_DATA_WIDTH(DataWidth),
    .AXI_ID_WIDTH(MasterIdWidth), .AXI_USER_WIDTH(UserWidth)
  ) qos_gated_masters [NumMasters-1:0] ();
  AXI_BUS #(
    .AXI_ADDR_WIDTH(AddrWidth), .AXI_DATA_WIDTH(DataWidth),
    .AXI_ID_WIDTH(MasterIdWidth), .AXI_USER_WIDTH(UserWidth)
  ) qos_admitted_masters [NumMasters-1:0] ();
  AXI_BUS #(
    .AXI_ADDR_WIDTH(AddrWidth), .AXI_DATA_WIDTH(DataWidth),
    .AXI_ID_WIDTH(MasterIdWidth), .AXI_USER_WIDTH(UserWidth)
  ) isolated_masters [NumMasters-1:0] ();
  AXI_BUS #(
    .AXI_ADDR_WIDTH(AddrWidth), .AXI_DATA_WIDTH(DataWidth),
    .AXI_ID_WIDTH(MasterIdWidth + $clog2(NumMasters)), .AXI_USER_WIDTH(UserWidth)
  ) fabric_targets [NumTargets-1:0] ();
  logic [NumMasters-1:0] ingress_fabric_rst_ni;

  for (genvar master = 0; master < NumMasters; master++) begin : gen_ingress
    if (!BypassIngressCdc) begin : gen_ingress_reset_sync
      logic ingress_arst_ni;
      (* ASYNC_REG = "TRUE" *) logic [1:0] ingress_rst_sync_q;

      // Assert with either input reset, but release only on fabric clock edges.
      assign ingress_arst_ni = fabric_rst_ni && master_rst_ni[master];
      always_ff @(posedge fabric_clk_i or negedge ingress_arst_ni) begin
        if (!ingress_arst_ni)
          ingress_rst_sync_q <= '0;
        else
          ingress_rst_sync_q <= {ingress_rst_sync_q[0], 1'b1};
      end
      assign ingress_fabric_rst_ni[master] = ingress_rst_sync_q[1];
    end else begin : gen_ingress_reset_bypass
      assign ingress_fabric_rst_ni[master] = fabric_rst_ni;
    end

    if (BypassIngressCdc) begin : gen_normalized_bypass
      // A typed endpoint chain already terminates in fabric_clk_i. Do not put
      // another asynchronous FIFO behind that explicit CDC boundary.
      `AXI_ASSIGN(fabric_masters[master], masters[master])
    end else begin : gen_async_cdc
      ocn_axi_ingress_cdc #(
        .IdWidth(MasterIdWidth),
        .AddrWidth(AddrWidth),
        .DataWidth(DataWidth),
        .UserWidth(UserWidth),
        .LogDepth(CdcLogDepth),
        .SyncStages(CdcSyncStages)
      ) i_ingress_cdc (
        .src_clk_i(master_clk_i[master]),
        .src_rst_ni(master_rst_ni[master]),
        .src_axi(masters[master]),
        .fabric_clk_i(fabric_clk_i),
        // Flush both halves of this source's asynchronous FIFOs so a response
        // accepted before a source-only reset cannot reappear after release.
        .fabric_rst_ni(ingress_fabric_rst_ni[master]),
        .fabric_axi(fabric_masters[master])
      );
    end

`ifdef OCN_DIAG_DIRECT_XBAR
    `AXI_ASSIGN(qos_admitted_masters[master], fabric_masters[master])
`else
`ifdef OCN_DIAG_BYPASS_SOURCE_ISOLATION
    `AXI_ASSIGN(isolated_masters[master], fabric_masters[master])
`else
    ocn_axi_source_isolation i_source_isolation (
      .clk_i(fabric_clk_i), .fabric_rst_ni(fabric_rst_ni), .source_rst_ni(master_rst_ni[master]),
      .upstream_axi(fabric_masters[master]), .downstream_axi(isolated_masters[master])
    );
`endif

`ifdef OCN_DIAG_BYPASS_ACCESS_FILTER
    `AXI_ASSIGN(authorized_masters[master], isolated_masters[master])
`else
    ocn_axi_access_filter #(
      .NumMasters(NumMasters),
      .NumRegions(NumRegions),
      .AddrWidth(AddrWidth),
      .DataWidth(DataWidth),
      .IdWidth(MasterIdWidth),
      .UserWidth(UserWidth),
      .TargetIdxWidth(TargetIdxWidth),
      .MasterIdxWidth(MasterIdxWidth)
    ) i_access_filter (
      .clk_i(fabric_clk_i),
      .rst_ni(fabric_rst_ni),
      .master_idx_i(MasterIdxWidth'(master)),
      .upstream_axi(isolated_masters[master]),
      .downstream_axi(authorized_masters[master]),
      .region_start_i(region_start_i),
      .region_end_i(region_end_i),
      .region_target_i(region_target_i),
      .acl_mask_i(acl_mask_i),
      .aw_decode_error_o(),
      .aw_access_error_o(),
      .ar_decode_error_o(),
      .ar_access_error_o()
    );
`endif
`endif

    // Observe the normalized fabric-side stream. This keeps every metric in
    // fabric_clk_i and includes ingress CDC/isolation backpressure.
    ocn_axi_path_telemetry i_master_telemetry (
      .clk_i(fabric_clk_i), .rst_ni(fabric_rst_ni),
      .counter_clear_i(telemetry_clear_i), .axi(fabric_masters[master]),
      .accepted_count_o(master_accepted_count_o[master]),
      .completed_count_o(master_completed_count_o[master]),
      .outstanding_o(master_outstanding_o[master]),
      .outstanding_hwm_o(master_outstanding_hwm_o[master]),
      .outstanding_cycles_o(master_outstanding_cycles_o[master]),
      .command_stall_cycles_o(master_command_stall_cycles_o[master]),
      .response_stall_cycles_o(master_response_stall_cycles_o[master]),
      .command_wait_cycles_o(master_command_wait_cycles_o[master]),
      .command_wait_max_o(master_command_wait_max_o[master]),
      .max_service_gap_o(master_max_service_gap_o[master]),
      .response_error_count_o(master_response_error_count_o[master]),
      .command_wait_histogram_o(master_command_wait_histogram_o[master]),
      .overflow_sticky_o(master_overflow_status_o[master])
    );
  end

  for (genvar target = 0; target < NumTargets; target++) begin : gen_target_telemetry
    `AXI_ASSIGN(targets[target], fabric_targets[target])
    ocn_axi_path_telemetry i_target_telemetry (
      .clk_i(fabric_clk_i), .rst_ni(fabric_rst_ni),
      .counter_clear_i(telemetry_clear_i), .axi(fabric_targets[target]),
      .accepted_count_o(target_accepted_count_o[target]),
      .completed_count_o(target_completed_count_o[target]),
      .outstanding_o(target_outstanding_o[target]),
      .outstanding_hwm_o(target_outstanding_hwm_o[target]),
      .outstanding_cycles_o(target_outstanding_cycles_o[target]),
      .command_stall_cycles_o(target_command_stall_cycles_o[target]),
      .response_stall_cycles_o(target_response_stall_cycles_o[target]),
      .command_wait_cycles_o(target_command_wait_cycles_o[target]),
      .command_wait_max_o(target_command_wait_max_o[target]),
      .max_service_gap_o(target_max_service_gap_o[target]),
      .command_wait_histogram_o(target_command_wait_histogram_o[target]),
      .overflow_sticky_o(target_overflow_status_o[target])
    );
  end

`ifndef OCN_DIAG_DIRECT_XBAR
  if (EnableQos) begin : gen_qos
    logic [NumMasters-1:0][1:0] source_priority;
    for (genvar master = 0; master < NumMasters; master++) begin : gen_source
      assign source_priority[master] = qos_source_cfg_i[master][2:1];
      ocn_axi_command_gate i_command_gate (
        .gate_i(qos_source_cfg_i[master][0]),
        .axi_in(authorized_masters[master]),
        .axi_out(qos_gated_masters[master])
      );
    end
    ocn_axi_target_qos_admission #(
      .NumSources(NumMasters), .NumTargets(NumTargets), .NumRegions(NumRegions),
      .AddrWidth(AddrWidth), .EnableCommandHold(1'b1), .CommandHoldFallThrough(1'b0)
    ) i_target_qos (
      .clk_i(fabric_clk_i), .rst_ni(fabric_rst_ni), .counter_clear_i(telemetry_clear_i),
      .source_priority_i(source_priority), .source_cfg_i(qos_source_cfg_i),
      .target_cfg_i(qos_target_cfg_i), .aging_cfg_i(qos_aging_cfg_i),
      .region_start_i, .region_end_i, .region_target_i,
      .axi_in(qos_gated_masters), .axi_out(qos_admitted_masters),
      .grant_count_o(qos_grant_count_o), .max_service_gap_o(qos_max_service_gap_o),
      .max_age_o(qos_max_age_o), .promotion_count_o(qos_promotion_count_o),
      .budget_blocked_cycles_o(qos_budget_blocked_cycles_o)
    );
  end else begin : gen_qos_bypass
    for (genvar master = 0; master < NumMasters; master++) begin : gen_source
      `AXI_ASSIGN(qos_admitted_masters[master], authorized_masters[master])
    end
    assign qos_grant_count_o = '0;
    assign qos_max_service_gap_o = '0;
    assign qos_max_age_o = '0;
    assign qos_promotion_count_o = '0;
    assign qos_budget_blocked_cycles_o = '0;
  end
`else
  assign qos_grant_count_o = '0;
  assign qos_max_service_gap_o = '0;
  assign qos_max_age_o = '0;
  assign qos_promotion_count_o = '0;
  assign qos_budget_blocked_cycles_o = '0;
`endif

  ocn_shared_xbar #(
    .NumMasters(NumMasters),
    .NumTargets(NumTargets),
    .NumAddrRules(NumAddrRules),
    .AddrWidth(AddrWidth),
    .DataWidth(DataWidth),
    .MasterIdWidth(MasterIdWidth),
    .UserWidth(UserWidth),
    .MaxMasterTransactions(MaxMasterTransactions),
    .MaxTargetTransactions(MaxTargetTransactions),
    .rule_t(rule_t)
  ) i_shared_xbar (
    .clk_i(fabric_clk_i),
    .rst_ni(fabric_rst_ni),
    .masters(qos_admitted_masters),
    .targets(fabric_targets),
    .addr_map_i(addr_map_i)
  );
endmodule
