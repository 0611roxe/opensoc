// Configuration-plane composition for the multi-clock AXI crossbar.
// The configuration interface shares fabric_clk_i. Source status crosses into
// that clock through two-flop synchronizers; only a synchronized all-idle
// indication can activate a shadow ACL policy.
module ocn_cfg_multiclock_xbar #(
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
  parameter bit FabricEnableReset = 1'b0,
  parameter logic [NumMasters-1:0][NumRegions-1:0] AclReset = '0,
  parameter logic [NumMasters-1:0][NumRegions-1:0] QuiesceAcl = '0,
  parameter logic [NumMasters-1:0] RequiredUngatedMasterMask = '0,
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

  input logic [ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH-1:0] cfg_awaddr_i,
  input logic cfg_awvalid_i,
  output logic cfg_awready_o,
  input logic [31:0] cfg_wdata_i,
  input logic [3:0] cfg_wstrb_i,
  input logic cfg_wvalid_i,
  output logic cfg_wready_o,
  output logic [1:0] cfg_bresp_o,
  output logic cfg_bvalid_o,
  input logic cfg_bready_i,
  input logic [ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH-1:0] cfg_araddr_i,
  input logic cfg_arvalid_i,
  output logic cfg_arready_o,
  output logic [31:0] cfg_rdata_o,
  output logic [1:0] cfg_rresp_o,
  output logic cfg_rvalid_o,
  input logic cfg_rready_i,

  output logic fabric_enable_o,
  output logic quiesce_o,
  output logic cfg_apply_pulse_o,
  output logic fabric_idle_o,
  output logic [NumMasters-1:0][31:0] master_cfg_o,
  output logic [NumMasters-1:0][31:0] decerr_count_o,
  output logic [NumMasters-1:0][31:0] master_accepted_count_o,
  output logic [NumMasters-1:0][31:0] master_completed_count_o,
  output logic [NumMasters-1:0][31:0] master_outstanding_o,
  output logic [NumMasters-1:0][31:0] master_outstanding_hwm_o,
  output logic [NumMasters-1:0][31:0] master_command_stall_cycles_o,
  output logic [NumMasters-1:0][31:0] master_response_stall_cycles_o,
  output logic [NumMasters-1:0] master_overflow_status_o,
  output logic [NumMasters-1:0][31:0] master_command_wait_max_o,
  output logic [NumMasters-1:0][31:0] master_max_service_gap_o,
  output logic [NumMasters-1:0][31:0] master_response_error_count_o,
  output logic [NumTargets-1:0][31:0] qos_grant_count_o,
  output logic [NumTargets-1:0][31:0] qos_max_service_gap_o,
  output logic [NumTargets-1:0][31:0] qos_max_age_o,
  output logic [NumMasters-1:0][31:0] qos_promotion_count_o,
  output logic [NumMasters-1:0][31:0] qos_budget_blocked_cycles_o
);
  logic [NumMasters-1:0] source_idle;
  (* ASYNC_REG = "TRUE" *) logic [NumMasters-1:0] idle_meta_q;
  (* ASYNC_REG = "TRUE" *) logic [NumMasters-1:0] idle_sync_q;
  logic [NumMasters-1:0][31:0] decerr_source;
  logic [NumMasters-1:0][31:0] decerr_gray_source;
  (* ASYNC_REG = "TRUE" *) logic [NumMasters-1:0][31:0] decerr_gray_meta_q;
  (* ASYNC_REG = "TRUE" *) logic [NumMasters-1:0][31:0] decerr_gray_sync_q;
  logic [NumMasters-1:0][31:0] cdc_error_count;
  logic [NumMasters-1:0][NumRegions-1:0] cfg_allow_regions;
  logic [NumMasters-1:0][NumRegions-1:0] cfg_read_regions_unused;
  logic [NumMasters-1:0][NumRegions-1:0] cfg_write_regions_unused;
  logic [NumMasters-1:0][NumRegions-1:0] cfg_nonsecure_regions_unused;
  logic [NumMasters-1:0][31:0] master_cfg_shadow_unused;
  logic [NumMasters-1:0][31:0] acl_mask_shadow_unused;
  logic [NumMasters-1:0][31:0] qos_source_cfg;
  logic [NumTargets-1:0][31:0] qos_target_cfg;
  logic [NumTargets-1:0][31:0] qos_aging_cfg;
  logic [NumTargets-1:0][31:0] qos_grant_count;
  logic [NumTargets-1:0][31:0] qos_max_service_gap;
  logic [NumTargets-1:0][31:0] qos_max_age;
  logic [NumMasters-1:0][31:0] qos_promotion_count;
  logic [NumMasters-1:0][31:0] qos_budget_blocked_cycles;
  logic [NumMasters-1:0][31:0] master_accepted_count;
  logic [NumMasters-1:0][31:0] master_completed_count;
  logic [NumMasters-1:0][31:0] master_outstanding;
  logic [NumMasters-1:0][31:0] master_outstanding_hwm;
  logic [NumMasters-1:0][31:0] master_outstanding_cycles;
  logic [NumMasters-1:0][31:0] master_command_stall_cycles;
  logic [NumMasters-1:0][31:0] master_response_stall_cycles;
  logic [NumMasters-1:0] master_overflow_status;
  logic [NumMasters-1:0][31:0] master_command_wait_cycles;
  logic [NumMasters-1:0][31:0] master_command_wait_max;
  logic [NumMasters-1:0][31:0] master_max_service_gap;
  logic [NumMasters-1:0][31:0] master_response_error_count;
  logic [NumMasters-1:0][7:0][31:0] master_command_wait_histogram;
  assign qos_grant_count_o = qos_grant_count;
  assign qos_max_service_gap_o = qos_max_service_gap;
  assign qos_max_age_o = qos_max_age;
  assign qos_promotion_count_o = qos_promotion_count;
  assign qos_budget_blocked_cycles_o = qos_budget_blocked_cycles;
  assign master_accepted_count_o = master_accepted_count;
  assign master_completed_count_o = master_completed_count;
  assign master_outstanding_o = master_outstanding;
  assign master_outstanding_hwm_o = master_outstanding_hwm;
  assign master_command_stall_cycles_o = master_command_stall_cycles;
  assign master_response_stall_cycles_o = master_response_stall_cycles;
  assign master_overflow_status_o = master_overflow_status;
  assign master_command_wait_max_o = master_command_wait_max;
  assign master_max_service_gap_o = master_max_service_gap;
  assign master_response_error_count_o = master_response_error_count;
  logic [NumMasters-1:0][NumRegions-1:0] effective_acl_mask;
  logic counter_clear_pulse;
  logic counter_clear_toggle_q;
  logic [NumMasters-1:0] counter_clear_source;
  logic [NumTargets-1:0][31:0] target_accepted_count;
  logic [NumTargets-1:0][31:0] target_completed_count;
  logic [NumTargets-1:0][31:0] target_outstanding;
  logic [NumTargets-1:0][31:0] target_outstanding_hwm;
  logic [NumTargets-1:0][31:0] target_outstanding_cycles;
  logic [NumTargets-1:0][31:0] target_command_stall_cycles;
  logic [NumTargets-1:0][31:0] target_response_stall_cycles;
  logic [NumTargets-1:0] target_overflow_status;
  logic [NumTargets-1:0][31:0] target_overflow_status_cfg;
  logic [NumMasters-1:0][31:0] master_overflow_status_cfg;
  logic [NumTargets-1:0][31:0] target_command_wait_cycles;
  logic [NumTargets-1:0][31:0] target_command_wait_max;
  logic [NumTargets-1:0][31:0] target_max_service_gap;
  logic [NumTargets-1:0][7:0][31:0] target_command_wait_histogram;

  function automatic logic [31:0] gray_to_binary(input logic [31:0] gray);
    logic [31:0] binary;
    begin
      binary[31] = gray[31];
      for (int index = 30; index >= 0; index--) begin
        binary[index] = binary[index + 1] ^ gray[index];
      end
      return binary;
    end
  endfunction

  for (genvar target = 0; target < NumTargets; target++) begin : gen_target_overflow_cfg
    assign target_overflow_status_cfg[target] = {31'b0, target_overflow_status[target]};
  end
  for (genvar master = 0; master < NumMasters; master++) begin : gen_master_overflow_cfg
    assign master_overflow_status_cfg[master] = {31'b0, master_overflow_status[master]};
  end

  always_ff @(posedge fabric_clk_i or negedge fabric_rst_ni) begin
    if (!fabric_rst_ni) begin
      idle_meta_q <= '0;
      idle_sync_q <= '0;
      decerr_gray_meta_q <= '0;
      decerr_gray_sync_q <= '0;
      counter_clear_toggle_q <= 1'b0;
    end else begin
      idle_meta_q <= source_idle;
      idle_sync_q <= idle_meta_q;
      decerr_gray_meta_q <= decerr_gray_source;
      decerr_gray_sync_q <= decerr_gray_meta_q;
      if (counter_clear_pulse) counter_clear_toggle_q <= ~counter_clear_toggle_q;
    end
  end

  assign fabric_idle_o = &idle_sync_q;
  assign cdc_error_count = '0;

  for (genvar master = 0; master < NumMasters; master++) begin : gen_master_status
    (* ASYNC_REG = "TRUE" *) logic counter_clear_meta_q;
    (* ASYNC_REG = "TRUE" *) logic counter_clear_sync_q;
    logic counter_clear_seen_q;
    logic [31:0] decerr_gray_source_q;

    always_ff @(posedge master_clk_i[master] or negedge master_rst_ni[master]) begin
      if (!master_rst_ni[master]) begin
        counter_clear_meta_q <= 1'b0;
        counter_clear_sync_q <= 1'b0;
        counter_clear_seen_q <= 1'b0;
        decerr_gray_source_q <= '0;
      end else begin
        counter_clear_meta_q <= counter_clear_toggle_q;
        counter_clear_sync_q <= counter_clear_meta_q;
        // Register Gray data in its source clock domain before crossing.  A
        // combinational encoder feeding the synchronizer is a CDC-10 hazard.
        decerr_gray_source_q <= decerr_source[master] ^ (decerr_source[master] >> 1);
        if (counter_clear_sync_q != counter_clear_seen_q) begin
          counter_clear_seen_q <= counter_clear_sync_q;
        end
      end
    end

    assign counter_clear_source[master] = counter_clear_sync_q ^ counter_clear_seen_q;
    assign decerr_gray_source[master] = decerr_gray_source_q;
    assign decerr_count_o[master] = gray_to_binary(decerr_gray_sync_q[master]);
    // Quiesce drains all mutable-policy traffic.  A generated immutable boot
    // mask may remain reachable so the authorized CPU can execute the code
    // that completes APPLY and RESUME.
    assign effective_acl_mask[master] = !fabric_enable_o ? '0 :
                                        (quiesce_o ? QuiesceAcl[master] :
                                                     cfg_allow_regions[master]);

    ocn_axi_master_status i_master_status (
      .clk_i(master_clk_i[master]),
      .rst_ni(master_rst_ni[master]),
      .counter_clear_i(counter_clear_source[master]),
      .aw_valid_i(masters[master].aw_valid), .aw_ready_i(masters[master].aw_ready),
      .b_valid_i(masters[master].b_valid), .b_ready_i(masters[master].b_ready),
      .b_resp_i(masters[master].b_resp),
      .ar_valid_i(masters[master].ar_valid), .ar_ready_i(masters[master].ar_ready),
      .r_valid_i(masters[master].r_valid), .r_ready_i(masters[master].r_ready),
      .r_last_i(masters[master].r_last), .r_resp_i(masters[master].r_resp),
      .idle_o(source_idle[master]),
      .decerr_count_o(decerr_source[master])
    );
  end

  ocn_cfg_axi_lite #(
    .NumMasters(NumMasters), .NumTargets(NumTargets), .NumRegions(NumRegions),
    .FabricEnableReset(FabricEnableReset), .AclReset(AclReset),
    .RequiredAcl(QuiesceAcl), .RequiredUngatedMasterMask(RequiredUngatedMasterMask)
  ) i_cfg_axi_lite (
    .clk_i(fabric_clk_i),
    .rst_ni(fabric_rst_ni),
    .s_awaddr_i(cfg_awaddr_i), .s_awvalid_i(cfg_awvalid_i), .s_awready_o(cfg_awready_o),
    .s_wdata_i(cfg_wdata_i), .s_wstrb_i(cfg_wstrb_i), .s_wvalid_i(cfg_wvalid_i),
    .s_wready_o(cfg_wready_o), .s_bresp_o(cfg_bresp_o), .s_bvalid_o(cfg_bvalid_o),
    .s_bready_i(cfg_bready_i), .s_araddr_i(cfg_araddr_i), .s_arvalid_i(cfg_arvalid_i),
    .s_arready_o(cfg_arready_o), .s_rdata_o(cfg_rdata_o), .s_rresp_o(cfg_rresp_o),
    .s_rvalid_o(cfg_rvalid_o), .s_rready_i(cfg_rready_i), .fabric_idle_i(fabric_idle_o),
    .decerr_count_i(decerr_count_o), .cdc_error_count_i(cdc_error_count),
    .target_request_count_i(target_accepted_count), .target_error_count_i('0),
    .target_outstanding_i(target_outstanding), .target_fifo_hwm_i(target_outstanding_hwm),
    .target_cdc_enabled_i('0),
    .target_cdc_fifo_hwm_i('0), .target_cdc_source_wait_cycles_i('0),
    .target_cdc_dest_command_wait_cycles_i('0), .target_cdc_dest_response_wait_cycles_i('0),
    .target_cdc_clock_active_status_i('0), .target_cdc_clear_pending_status_i('0),
    .target_cdc_overflow_status_i('0),
    .peripheral_request_count_i('0), .peripheral_error_count_i('0),
    .peripheral_input_transaction_count_i('0), .peripheral_input_beat_count_i('0),
    .peripheral_output_beat_count_i('0), .peripheral_wait_cycles_i('0),
    .peripheral_first_error_beat_i('0), .peripheral_recovery_max_cycles_i('0),
    .peripheral_overflow_status_i('0),
    .peripheral_outstanding_i('0), .peripheral_outstanding_hwm_i('0),
    .peripheral_outstanding_cycles_i('0),
    .island_local_miss_count_i('0), .island_timeout_count_i('0),
    .qos_grant_count_i(qos_grant_count), .qos_max_service_gap_i(qos_max_service_gap),
    .qos_max_age_i(qos_max_age), .qos_promotion_count_i(qos_promotion_count),
    .qos_budget_blocked_cycles_i(qos_budget_blocked_cycles),
    .target_completed_count_i(target_completed_count),
    .target_outstanding_hwm_i(target_outstanding_hwm),
    .target_outstanding_cycles_i(target_outstanding_cycles),
    .target_command_stall_cycles_i(target_command_stall_cycles),
    .target_response_stall_cycles_i(target_response_stall_cycles),
    .target_overflow_status_i(target_overflow_status_cfg),
    .master_accepted_count_i(master_accepted_count),
    .master_completed_count_i(master_completed_count), .master_outstanding_i(master_outstanding),
    .master_outstanding_hwm_i(master_outstanding_hwm),
    .master_outstanding_cycles_i(master_outstanding_cycles),
    .master_command_stall_cycles_i(master_command_stall_cycles),
    .master_response_stall_cycles_i(master_response_stall_cycles),
    .master_overflow_status_i(master_overflow_status_cfg),
    .master_command_wait_cycles_i(master_command_wait_cycles),
    .master_command_wait_max_i(master_command_wait_max),
    .master_max_service_gap_i(master_max_service_gap),
    .master_command_wait_histogram_i(master_command_wait_histogram),
    .target_command_wait_cycles_i(target_command_wait_cycles),
    .target_command_wait_max_i(target_command_wait_max),
    .target_max_service_gap_i(target_max_service_gap),
    .target_command_wait_histogram_i(target_command_wait_histogram),
    .fabric_enable_o(fabric_enable_o), .quiesce_o(quiesce_o),
    .cfg_apply_pulse_o(cfg_apply_pulse_o), .counter_clear_pulse_o(counter_clear_pulse),
    .master_cfg_o(master_cfg_o), .acl_mask_o(),
    .master_cfg_shadow_o(master_cfg_shadow_unused), .acl_mask_shadow_o(acl_mask_shadow_unused),
    .acl_allow_regions_o(cfg_allow_regions),
    .acl_read_regions_o(cfg_read_regions_unused),
    .acl_write_regions_o(cfg_write_regions_unused),
    .acl_nonsecure_regions_o(cfg_nonsecure_regions_unused),
    .qos_source_cfg_o(qos_source_cfg),
    .qos_target_cfg_o(qos_target_cfg),
    .qos_aging_cfg_o(qos_aging_cfg)
  );

  ocn_multiclock_xbar #(
    .NumMasters(NumMasters), .NumTargets(NumTargets), .NumAddrRules(NumAddrRules),
    .AddrWidth(AddrWidth), .DataWidth(DataWidth), .MasterIdWidth(MasterIdWidth),
    .UserWidth(UserWidth), .NumRegions(NumRegions), .CdcLogDepth(CdcLogDepth),
    .CdcSyncStages(CdcSyncStages),
    .BypassIngressCdc(BypassIngressCdc),
    .MaxMasterTransactions(MaxMasterTransactions), .MaxTargetTransactions(MaxTargetTransactions),
    .EnableQos(EnableQos),
    .rule_t(rule_t)
  ) i_multiclock_xbar (
    .master_clk_i(master_clk_i), .master_rst_ni(master_rst_ni), .masters(masters),
    .fabric_clk_i(fabric_clk_i), .fabric_rst_ni(fabric_rst_ni), .targets(targets),
    .addr_map_i(addr_map_i), .region_start_i(region_start_i), .region_end_i(region_end_i),
    .region_target_i(region_target_i), .acl_mask_i(effective_acl_mask),
    .qos_source_cfg_i(qos_source_cfg), .qos_target_cfg_i(qos_target_cfg),
    .qos_aging_cfg_i(qos_aging_cfg),
    .telemetry_clear_i(counter_clear_pulse),
    .master_accepted_count_o(master_accepted_count),
    .master_completed_count_o(master_completed_count), .master_outstanding_o(master_outstanding),
    .master_outstanding_hwm_o(master_outstanding_hwm),
    .master_outstanding_cycles_o(master_outstanding_cycles),
    .master_command_stall_cycles_o(master_command_stall_cycles),
    .master_response_stall_cycles_o(master_response_stall_cycles),
    .master_overflow_status_o(master_overflow_status),
    .master_command_wait_cycles_o(master_command_wait_cycles),
    .master_command_wait_max_o(master_command_wait_max),
    .master_max_service_gap_o(master_max_service_gap),
    .master_response_error_count_o(master_response_error_count),
    .master_command_wait_histogram_o(master_command_wait_histogram),
    .target_accepted_count_o(target_accepted_count),
    .target_completed_count_o(target_completed_count), .target_outstanding_o(target_outstanding),
    .target_outstanding_hwm_o(target_outstanding_hwm),
    .target_outstanding_cycles_o(target_outstanding_cycles),
    .target_command_stall_cycles_o(target_command_stall_cycles),
    .target_response_stall_cycles_o(target_response_stall_cycles),
    .target_overflow_status_o(target_overflow_status),
    .target_command_wait_cycles_o(target_command_wait_cycles),
    .target_command_wait_max_o(target_command_wait_max),
    .target_max_service_gap_o(target_max_service_gap),
    .target_command_wait_histogram_o(target_command_wait_histogram),
    .qos_grant_count_o(qos_grant_count), .qos_max_service_gap_o(qos_max_service_gap),
    .qos_max_age_o(qos_max_age), .qos_promotion_count_o(qos_promotion_count),
    .qos_budget_blocked_cycles_o(qos_budget_blocked_cycles)
  );
endmodule
