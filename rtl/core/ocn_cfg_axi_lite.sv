`timescale 1ns/1ps

module ocn_cfg_axi_lite #(
  parameter int unsigned NumMasters = 3,
  parameter int unsigned NumTargets = 1,
  parameter int unsigned NumRegions = 8,
  parameter int unsigned NumPeripherals = 1,
  parameter int unsigned NumIslands = 1,
  parameter int unsigned ApplyEpochWidth = 16,
  parameter int unsigned AddrWidth  = ocn_cfg_pkg::OCN_CFG_ADDR_WIDTH,
  parameter bit FabricEnableReset = 1'b0,
  parameter logic [NumMasters-1:0][NumRegions-1:0] AclReset = '0,
  // These boot invariants keep the software execution root reachable while
  // an atomic runtime update drains the ordinary data fabric.
  parameter logic [NumMasters-1:0][NumRegions-1:0] RequiredAcl = '0,
  parameter logic [NumMasters-1:0] RequiredUngatedMasterMask = '0
) (
  input  logic                            clk_i,
  input  logic                            rst_ni,

  input  logic [AddrWidth-1:0]            s_awaddr_i,
  input  logic                            s_awvalid_i,
  output logic                            s_awready_o,
  input  logic [31:0]                     s_wdata_i,
  input  logic [3:0]                      s_wstrb_i,
  input  logic                            s_wvalid_i,
  output logic                            s_wready_o,
  output logic [1:0]                      s_bresp_o,
  output logic                            s_bvalid_o,
  input  logic                            s_bready_i,
  input  logic [AddrWidth-1:0]            s_araddr_i,
  input  logic                            s_arvalid_i,
  output logic                            s_arready_o,
  output logic [31:0]                     s_rdata_o,
  output logic [1:0]                      s_rresp_o,
  output logic                            s_rvalid_o,
  input  logic                            s_rready_i,

  input  logic                            fabric_idle_i,
  input  logic [NumMasters-1:0][31:0]     decerr_count_i,
  input  logic [NumMasters-1:0][31:0]     cdc_error_count_i,
  input  logic [NumTargets-1:0][31:0]     target_request_count_i,
  input  logic [NumTargets-1:0][31:0]     target_error_count_i,
  input  logic [NumTargets-1:0][31:0]     target_outstanding_i,
  input  logic [NumTargets-1:0][31:0]     target_fifo_hwm_i,
  input  logic [NumTargets-1:0]           target_cdc_enabled_i,
  input  logic [NumTargets-1:0][31:0]     target_cdc_fifo_hwm_i,
  input  logic [NumTargets-1:0][31:0]     target_cdc_source_wait_cycles_i,
  input  logic [NumTargets-1:0][31:0]     target_cdc_dest_command_wait_cycles_i,
  input  logic [NumTargets-1:0][31:0]     target_cdc_dest_response_wait_cycles_i,
  input  logic [NumTargets-1:0][31:0]     target_cdc_clock_active_status_i,
  input  logic [NumTargets-1:0][31:0]     target_cdc_clear_pending_status_i,
  input  logic [NumTargets-1:0][31:0]     target_cdc_overflow_status_i,
  input  logic [NumPeripherals-1:0][31:0] peripheral_request_count_i,
  input  logic [NumPeripherals-1:0][31:0] peripheral_error_count_i,
  input  logic [NumPeripherals-1:0][31:0] peripheral_input_transaction_count_i,
  input  logic [NumPeripherals-1:0][31:0] peripheral_input_beat_count_i,
  input  logic [NumPeripherals-1:0][31:0] peripheral_output_beat_count_i,
  input  logic [NumPeripherals-1:0][31:0] peripheral_wait_cycles_i,
  input  logic [NumPeripherals-1:0][31:0] peripheral_first_error_beat_i,
  input  logic [NumPeripherals-1:0][31:0] peripheral_recovery_max_cycles_i,
  input  logic [NumPeripherals-1:0][31:0] peripheral_overflow_status_i,
  input  logic [NumPeripherals-1:0][31:0] peripheral_outstanding_i,
  input  logic [NumPeripherals-1:0][31:0] peripheral_outstanding_hwm_i,
  input  logic [NumPeripherals-1:0][31:0] peripheral_outstanding_cycles_i,
  input  logic [NumIslands-1:0][31:0]     island_local_miss_count_i,
  input  logic [NumIslands-1:0][31:0]     island_timeout_count_i,
  input  logic [NumTargets-1:0][31:0]     qos_grant_count_i,
  input  logic [NumTargets-1:0][31:0]     qos_max_service_gap_i,
  input  logic [NumTargets-1:0][31:0]     qos_max_age_i,
  input  logic [NumMasters-1:0][31:0]     qos_promotion_count_i,
  input  logic [NumMasters-1:0][31:0]     qos_budget_blocked_cycles_i,
  input  logic [NumTargets-1:0][31:0]     target_completed_count_i,
  input  logic [NumTargets-1:0][31:0]     target_outstanding_hwm_i,
  input  logic [NumTargets-1:0][31:0]     target_outstanding_cycles_i,
  input  logic [NumTargets-1:0][31:0]     target_command_stall_cycles_i,
  input  logic [NumTargets-1:0][31:0]     target_response_stall_cycles_i,
  input  logic [NumTargets-1:0][31:0]     target_overflow_status_i,
  input  logic [NumMasters-1:0][31:0]     master_accepted_count_i,
  input  logic [NumMasters-1:0][31:0]     master_completed_count_i,
  input  logic [NumMasters-1:0][31:0]     master_outstanding_i,
  input  logic [NumMasters-1:0][31:0]     master_outstanding_hwm_i,
  input  logic [NumMasters-1:0][31:0]     master_outstanding_cycles_i,
  input  logic [NumMasters-1:0][31:0]     master_command_stall_cycles_i,
  input  logic [NumMasters-1:0][31:0]     master_response_stall_cycles_i,
  input  logic [NumMasters-1:0][31:0]     master_overflow_status_i,
  input  logic [NumMasters-1:0][31:0]     master_command_wait_cycles_i,
  input  logic [NumMasters-1:0][31:0]     master_command_wait_max_i,
  input  logic [NumMasters-1:0][31:0]     master_max_service_gap_i,
  input  logic [NumMasters-1:0][7:0][31:0] master_command_wait_histogram_i,
  input  logic [NumTargets-1:0][31:0]     target_command_wait_cycles_i,
  input  logic [NumTargets-1:0][31:0]     target_command_wait_max_i,
  input  logic [NumTargets-1:0][31:0]     target_max_service_gap_i,
  input  logic [NumTargets-1:0][7:0][31:0] target_command_wait_histogram_i,

  output logic                            fabric_enable_o,
  output logic                            quiesce_o,
  output logic                            cfg_apply_pulse_o,
  output logic                            counter_clear_pulse_o,
  output logic [NumMasters-1:0][31:0]     master_cfg_o,
  output logic [NumMasters-1:0][31:0]     acl_mask_o,
  output logic [NumMasters-1:0][31:0]     master_cfg_shadow_o,
  output logic [NumMasters-1:0][31:0]     acl_mask_shadow_o,
  output logic [NumMasters-1:0][NumRegions-1:0] acl_allow_regions_o,
  output logic [NumMasters-1:0][NumRegions-1:0] acl_read_regions_o,
  output logic [NumMasters-1:0][NumRegions-1:0] acl_write_regions_o,
  output logic [NumMasters-1:0][NumRegions-1:0] acl_nonsecure_regions_o,
  // QoS values change atomically with the existing idle/apply protocol.
  // source_cfg[0] is strict command admission and [2:1] is P0-P3 base class.
  output logic [NumMasters-1:0][31:0] qos_source_cfg_o,
  // target_cfg[7:0] is the maximum consecutive P0 grant quantum.
  output logic [NumTargets-1:0][31:0] qos_target_cfg_o,
  // aging_cfg packs three eligible-cycle promotion thresholds.
  output logic [NumTargets-1:0][31:0] qos_aging_cfg_o
);

  import ocn_cfg_pkg::*;

  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;
  localparam logic [AddrWidth-1:0] MST_CFG_END =
      OCN_CFG_MST_CFG_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] ACL_END =
      OCN_CFG_ACL_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] DECERR_END =
      OCN_CFG_DECERR_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] CDCERR_END =
      OCN_CFG_CDCERR_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] TARGET_REQ_END =
      OCN_CFG_TARGET_REQ_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_ERR_END =
      OCN_CFG_TARGET_ERR_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_OUT_END =
      OCN_CFG_TARGET_OUT_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_STAT_END =
      OCN_CFG_TARGET_STAT_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_HWM_END =
      OCN_CFG_TARGET_HWM_BASE + AddrWidth'(NumTargets * 4);
  localparam int unsigned AclWords = (NumRegions + 31) / 32;
  function automatic logic [NumMasters-1:0][AclWords-1:0][31:0] pack_acl_reset(
    input logic [NumMasters-1:0][NumRegions-1:0] dense
  );
    logic [NumMasters-1:0][AclWords-1:0][31:0] packed_value;
    begin
      packed_value = '0;
      for (int unsigned master = 0; master < NumMasters; master++) begin
        for (int unsigned region = 0; region < NumRegions; region++) begin
          packed_value[master][region / 32][region % 32] = dense[master][region];
        end
      end
      return packed_value;
    end
  endfunction

  localparam logic [AddrWidth-1:0] ACL_ALLOW_END =
      OCN_CFG_ACL_ALLOW_BASE + AddrWidth'(NumMasters * AclWords * 4);
  localparam logic [AddrWidth-1:0] ACL_READ_END =
      OCN_CFG_ACL_READ_BASE + AddrWidth'(NumMasters * AclWords * 4);
  localparam logic [AddrWidth-1:0] ACL_WRITE_END =
      OCN_CFG_ACL_WRITE_BASE + AddrWidth'(NumMasters * AclWords * 4);
  localparam logic [AddrWidth-1:0] ACL_NONSECURE_END =
      OCN_CFG_ACL_NONSECURE_BASE + AddrWidth'(NumMasters * AclWords * 4);
  localparam logic [AddrWidth-1:0] PERIPHERAL_REQ_END =
      OCN_CFG_PERIPHERAL_REQ_BASE + AddrWidth'(NumPeripherals * 4);
  localparam logic [AddrWidth-1:0] PERIPHERAL_ERR_END =
      OCN_CFG_PERIPHERAL_ERR_BASE + AddrWidth'(NumPeripherals * 4);
  localparam logic [AddrWidth-1:0] PERIPHERAL_INPUT_TX_END =
      OCN_CFG_PERIPHERAL_INPUT_TX_BASE + AddrWidth'(NumPeripherals * 4);
  localparam logic [AddrWidth-1:0] PERIPHERAL_INPUT_BEAT_END =
      OCN_CFG_PERIPHERAL_INPUT_BEAT_BASE + AddrWidth'(NumPeripherals * 4);
  localparam logic [AddrWidth-1:0] PERIPHERAL_OUTPUT_BEAT_END =
      OCN_CFG_PERIPHERAL_OUTPUT_BEAT_BASE + AddrWidth'(NumPeripherals * 4);
  localparam logic [AddrWidth-1:0] PERIPHERAL_WAIT_END =
      OCN_CFG_PERIPHERAL_WAIT_BASE + AddrWidth'(NumPeripherals * 4);
  localparam logic [AddrWidth-1:0] PERIPHERAL_FIRST_ERROR_END =
      OCN_CFG_PERIPHERAL_FIRST_ERROR_BASE + AddrWidth'(NumPeripherals * 4);
  localparam logic [AddrWidth-1:0] PERIPHERAL_RECOVERY_MAX_END =
      OCN_CFG_PERIPHERAL_RECOVERY_MAX_BASE + AddrWidth'(NumPeripherals * 4);
  localparam logic [AddrWidth-1:0] PERIPHERAL_OVERFLOW_END =
      OCN_CFG_PERIPHERAL_OVERFLOW_BASE + AddrWidth'(NumPeripherals * 4);
  localparam logic [AddrWidth-1:0] PERIPHERAL_OUTSTANDING_END =
      OCN_CFG_PERIPHERAL_OUTSTANDING_BASE + AddrWidth'(NumPeripherals * 4);
  localparam logic [AddrWidth-1:0] PERIPHERAL_OUTSTANDING_HWM_END =
      OCN_CFG_PERIPHERAL_OUTSTANDING_HWM_BASE + AddrWidth'(NumPeripherals * 4);
  localparam logic [AddrWidth-1:0] PERIPHERAL_OUTSTANDING_CYCLES_END =
      OCN_CFG_PERIPHERAL_OUTSTANDING_CYCLES_BASE + AddrWidth'(NumPeripherals * 4);
  localparam logic [AddrWidth-1:0] ISLAND_MISS_END =
      OCN_CFG_ISLAND_MISS_BASE + AddrWidth'(NumIslands * 4);
  localparam logic [AddrWidth-1:0] ISLAND_TIMEOUT_END =
      OCN_CFG_ISLAND_TIMEOUT_BASE + AddrWidth'(NumIslands * 4);
  localparam logic [AddrWidth-1:0] QOS_SOURCE_END =
      OCN_CFG_QOS_SOURCE_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] QOS_TARGET_END =
      OCN_CFG_QOS_TARGET_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] QOS_AGING_END =
      OCN_CFG_QOS_AGING_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] QOS_GRANT_END =
      OCN_CFG_QOS_GRANT_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] QOS_GAP_END =
      OCN_CFG_QOS_GAP_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] QOS_AGE_END =
      OCN_CFG_QOS_AGE_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] QOS_PROMOTE_END =
      OCN_CFG_QOS_PROMOTE_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] QOS_BUDGET_END =
      OCN_CFG_QOS_BUDGET_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] TARGET_COMPLETE_END =
      OCN_CFG_TARGET_COMPLETE_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_OUT_HWM_END =
      OCN_CFG_TARGET_OUT_HWM_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_OUT_CYCLES_END =
      OCN_CFG_TARGET_OUT_CYCLES_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_CMD_STALL_END =
      OCN_CFG_TARGET_CMD_STALL_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_RESP_STALL_END =
      OCN_CFG_TARGET_RESP_STALL_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_OVERFLOW_END =
      OCN_CFG_TARGET_OVERFLOW_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] MASTER_ACCEPT_END =
      OCN_CFG_MASTER_ACCEPT_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] MASTER_COMPLETE_END =
      OCN_CFG_MASTER_COMPLETE_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] MASTER_OUT_END =
      OCN_CFG_MASTER_OUT_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] MASTER_OUT_HWM_END =
      OCN_CFG_MASTER_OUT_HWM_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] MASTER_OUT_CYCLES_END =
      OCN_CFG_MASTER_OUT_CYCLES_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] MASTER_CMD_STALL_END =
      OCN_CFG_MASTER_CMD_STALL_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] MASTER_RESP_STALL_END =
      OCN_CFG_MASTER_RESP_STALL_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] MASTER_OVERFLOW_END =
      OCN_CFG_MASTER_OVERFLOW_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] MASTER_WAIT_CYCLES_END =
      OCN_CFG_MASTER_WAIT_CYCLES_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] MASTER_WAIT_MAX_END =
      OCN_CFG_MASTER_WAIT_MAX_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] MASTER_SERVICE_GAP_END =
      OCN_CFG_MASTER_SERVICE_GAP_BASE + AddrWidth'(NumMasters * 4);
  localparam logic [AddrWidth-1:0] TARGET_WAIT_CYCLES_END =
      OCN_CFG_TARGET_WAIT_CYCLES_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_WAIT_MAX_END =
      OCN_CFG_TARGET_WAIT_MAX_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_SERVICE_GAP_END =
      OCN_CFG_TARGET_SERVICE_GAP_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_CDC_FIFO_HWM_END =
      OCN_CFG_TARGET_CDC_FIFO_HWM_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_CDC_SOURCE_WAIT_END =
      OCN_CFG_TARGET_CDC_SOURCE_WAIT_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_CDC_OVERFLOW_END =
      OCN_CFG_TARGET_CDC_OVERFLOW_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_CDC_DEST_COMMAND_WAIT_END =
      OCN_CFG_TARGET_CDC_DEST_COMMAND_WAIT_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_CDC_DEST_RESPONSE_WAIT_END =
      OCN_CFG_TARGET_CDC_DEST_RESPONSE_WAIT_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_CDC_CLOCK_ACTIVE_END =
      OCN_CFG_TARGET_CDC_CLOCK_ACTIVE_BASE + AddrWidth'(NumTargets * 4);
  localparam logic [AddrWidth-1:0] TARGET_CDC_CLEAR_PENDING_END =
      OCN_CFG_TARGET_CDC_CLEAR_PENDING_BASE + AddrWidth'(NumTargets * 4);
  localparam int unsigned TargetIndexWidth = (NumTargets > 1) ? $clog2(NumTargets) : 1;

  logic [AddrWidth-1:0] awaddr_q;
  logic                 aw_pending_q;
  logic [31:0]          wdata_q;
  logic [3:0]           wstrb_q;
  logic                 w_pending_q;
  logic                 bvalid_q;
  logic [1:0]           bresp_q;
  logic                 rvalid_q;
  logic [31:0]          rdata_q;
  logic [1:0]           rresp_q;
  logic                 apply_requested_q;
  logic                 apply_cancelled_q;
  logic                 apply_error_q;
  logic [ApplyEpochWidth-1:0] apply_epoch_q;
  logic [NumMasters-1:0][31:0] master_cfg_q;
  logic [NumMasters-1:0][31:0] master_cfg_shadow_q;
  logic [NumMasters-1:0][AclWords-1:0][31:0] acl_allow_q;
  logic [NumMasters-1:0][AclWords-1:0][31:0] acl_read_q;
  logic [NumMasters-1:0][AclWords-1:0][31:0] acl_write_q;
  logic [NumMasters-1:0][AclWords-1:0][31:0] acl_nonsecure_q;
  logic [NumMasters-1:0][AclWords-1:0][31:0] acl_allow_shadow_q;
  logic [NumMasters-1:0][AclWords-1:0][31:0] acl_read_shadow_q;
  logic [NumMasters-1:0][AclWords-1:0][31:0] acl_write_shadow_q;
  logic [NumMasters-1:0][AclWords-1:0][31:0] acl_nonsecure_shadow_q;
  logic [NumMasters-1:0][31:0] qos_source_q;
  logic [NumMasters-1:0][31:0] qos_source_shadow_q;
  logic [NumTargets-1:0][31:0] qos_target_q;
  logic [NumTargets-1:0][31:0] qos_target_shadow_q;
  logic [NumTargets-1:0][31:0] qos_aging_q;
  logic [NumTargets-1:0][31:0] qos_aging_shadow_q;
  logic snapshot_valid_q;
  logic [15:0] snapshot_epoch_q;
  logic [NumMasters-1:0][31:0] decerr_snapshot_q;
  logic [NumMasters-1:0][31:0] cdc_error_snapshot_q;
  logic [NumTargets-1:0][31:0] target_request_snapshot_q;
  logic [NumTargets-1:0][31:0] target_error_snapshot_q;
  logic [NumTargets-1:0][31:0] target_outstanding_snapshot_q;
  logic [NumTargets-1:0][31:0] target_fifo_hwm_snapshot_q;
  logic [NumTargets-1:0] target_cdc_enabled_snapshot_q;
  logic [NumPeripherals-1:0][31:0] peripheral_request_snapshot_q;
  logic [NumPeripherals-1:0][31:0] peripheral_error_snapshot_q;
  logic [NumPeripherals-1:0][31:0] peripheral_input_transaction_snapshot_q;
  logic [NumPeripherals-1:0][31:0] peripheral_input_beat_snapshot_q;
  logic [NumPeripherals-1:0][31:0] peripheral_output_beat_snapshot_q;
  logic [NumPeripherals-1:0][31:0] peripheral_wait_snapshot_q;
  logic [NumPeripherals-1:0][31:0] peripheral_first_error_snapshot_q;
  logic [NumPeripherals-1:0][31:0] peripheral_recovery_max_snapshot_q;
  logic [NumPeripherals-1:0][31:0] peripheral_overflow_snapshot_q;
  logic [NumPeripherals-1:0][31:0] peripheral_outstanding_snapshot_q;
  logic [NumPeripherals-1:0][31:0] peripheral_outstanding_hwm_snapshot_q;
  logic [NumPeripherals-1:0][31:0] peripheral_outstanding_cycles_snapshot_q;
  logic [NumIslands-1:0][31:0] island_local_miss_snapshot_q;
  logic [NumIslands-1:0][31:0] island_timeout_snapshot_q;
  logic [NumTargets-1:0][31:0] qos_grant_snapshot_q;
  logic [NumTargets-1:0][31:0] qos_max_service_gap_snapshot_q;
  logic [NumTargets-1:0][31:0] qos_max_age_snapshot_q;
  logic [NumMasters-1:0][31:0] qos_promotion_snapshot_q;
  logic [NumMasters-1:0][31:0] qos_budget_blocked_snapshot_q;
  logic [NumTargets-1:0][31:0] target_completed_snapshot_q;
  logic [NumTargets-1:0][31:0] target_outstanding_hwm_snapshot_q;
  logic [NumTargets-1:0][31:0] target_outstanding_cycles_snapshot_q;
  logic [NumTargets-1:0][31:0] target_command_stall_snapshot_q;
  logic [NumTargets-1:0][31:0] target_response_stall_snapshot_q;
  logic [NumTargets-1:0][31:0] target_overflow_snapshot_q;
  logic [NumMasters-1:0][31:0] master_accepted_snapshot_q;
  logic [NumMasters-1:0][31:0] master_completed_snapshot_q;
  logic [NumMasters-1:0][31:0] master_outstanding_snapshot_q;
  logic [NumMasters-1:0][31:0] master_outstanding_hwm_snapshot_q;
  logic [NumMasters-1:0][31:0] master_outstanding_cycles_snapshot_q;
  logic [NumMasters-1:0][31:0] master_command_stall_snapshot_q;
  logic [NumMasters-1:0][31:0] master_response_stall_snapshot_q;
  logic [NumMasters-1:0][31:0] master_overflow_snapshot_q;
  logic [NumMasters-1:0][31:0] master_command_wait_cycles_snapshot_q;
  logic [NumMasters-1:0][31:0] master_command_wait_max_snapshot_q;
  logic [NumMasters-1:0][31:0] master_max_service_gap_snapshot_q;
  logic [NumMasters-1:0][7:0][31:0] master_command_wait_histogram_snapshot_q;
  logic [NumTargets-1:0][31:0] target_command_wait_cycles_snapshot_q;
  logic [NumTargets-1:0][31:0] target_command_wait_max_snapshot_q;
  logic [NumTargets-1:0][31:0] target_max_service_gap_snapshot_q;
  logic [NumTargets-1:0][7:0][31:0] target_command_wait_histogram_snapshot_q;
  logic [NumTargets-1:0][31:0] target_cdc_fifo_hwm_snapshot_q;
  logic [NumTargets-1:0][31:0] target_cdc_source_wait_snapshot_q;
  logic [NumTargets-1:0][31:0] target_cdc_dest_command_wait_snapshot_q;
  logic [NumTargets-1:0][31:0] target_cdc_dest_response_wait_snapshot_q;
  logic [NumTargets-1:0][31:0] target_cdc_clock_active_snapshot_q;
  logic [NumTargets-1:0][31:0] target_cdc_clear_pending_snapshot_q;
  logic [NumTargets-1:0][31:0] target_cdc_overflow_snapshot_q;

  initial begin
    if ((ApplyEpochWidth == 0) || (ApplyEpochWidth > 16))
      $fatal(1, "ApplyEpochWidth must be in 1..16");
    if ((RequiredAcl & ~AclReset) != '0)
      $fatal(1, "RequiredAcl must be present in AclReset");
  end

  function automatic logic byte_enabled(
    input logic [3:0] strb,
    input int unsigned bit_index
  );
    byte_enabled = strb[bit_index / 8];
  endfunction

  function automatic logic [AddrWidth-1:0] cfg_index(
    input logic [AddrWidth-1:0] addr,
    input logic [AddrWidth-1:0] base
  );
    logic [AddrWidth-1:0] offset;
    begin
      offset = addr - base;
      cfg_index = offset >> 2;
    end
  endfunction

  function automatic logic histogram_addr_valid(
    input logic [AddrWidth-1:0] addr,
    input logic [AddrWidth-1:0] base,
    input int unsigned endpoint_count
  );
    logic [AddrWidth-1:0] offset;
    begin
      offset = addr - base;
      histogram_addr_valid = (addr >= base) &&
          (offset < AddrWidth'(8 * 16'h40)) &&
          (int'(offset[5:0]) < int'(endpoint_count * 4));
    end
  endfunction

  function automatic logic shadow_configuration_valid();
    logic valid;
    logic [31:0] last_region_mask;
    int unsigned last_region_bits;
    begin
      valid = 1'b1;
      // Source fields: refill[31:24], quota[15:8], priority[2:1], gate[0].
      for (int unsigned master = 0; master < NumMasters; master++) begin
        if ((qos_source_shadow_q[master] & 32'h00ff_00f8) != 0) valid = 1'b0;
        if (RequiredUngatedMasterMask[master] && qos_source_shadow_q[master][0]) valid = 1'b0;
        for (int unsigned region = 0; region < NumRegions; region++) begin
          if (RequiredAcl[master][region] &&
              !acl_allow_shadow_q[master][region / 32][region % 32]) valid = 1'b0;
        end
      end
      // Target fields: enable[31], P0 grant quantum[7:0].
      for (int unsigned target = 0; target < NumTargets; target++) begin
        if ((qos_target_shadow_q[target] & 32'h7fff_ff00) != 0) valid = 1'b0;
      end
      last_region_bits = NumRegions % 32;
      if (last_region_bits != 0) begin
        last_region_mask = (32'h1 << last_region_bits) - 1'b1;
        for (int unsigned master = 0; master < NumMasters; master++) begin
          if ((acl_allow_shadow_q[master][AclWords-1] & ~last_region_mask) != 0) valid = 1'b0;
          if ((acl_read_shadow_q[master][AclWords-1] & ~last_region_mask) != 0) valid = 1'b0;
          if ((acl_write_shadow_q[master][AclWords-1] & ~last_region_mask) != 0) valid = 1'b0;
          if ((acl_nonsecure_shadow_q[master][AclWords-1] & ~last_region_mask) != 0) valid = 1'b0;
        end
      end
      return valid;
    end
  endfunction

  function automatic logic [31:0] read_data(input logic [AddrWidth-1:0] addr);
    logic [31:0] data;
    logic [AddrWidth-1:0] index;
    int unsigned master_index;
    int unsigned word_index;
    int unsigned address_offset;
    int unsigned hist_bin;
    begin
      data = 32'h0;
      if (addr == OCN_CFG_ID_ADDR) begin
        data = OCN_CFG_ID_VALUE;
      end else if (addr == OCN_CFG_VERSION_ADDR) begin
        data = OCN_CFG_VERSION_VALUE;
      end else if (addr == OCN_CFG_CTRL_ADDR) begin
        data[OCN_CTRL_FABRIC_ENABLE_BIT] = fabric_enable_o;
        data[OCN_CTRL_QUIESCE_BIT] = quiesce_o;
      end else if (addr == OCN_CFG_STATUS_ADDR) begin
        data[OCN_STATUS_IDLE_BIT] = fabric_idle_i;
        data[OCN_STATUS_APPLY_BIT] = apply_requested_q;
        data[OCN_STATUS_FABRIC_EN_BIT] = fabric_enable_o;
        data[OCN_STATUS_QUIESCE_BIT] = quiesce_o;
        data[OCN_STATUS_APPLY_CANCELLED_BIT] = apply_cancelled_q;
        data[OCN_STATUS_APPLY_ERROR_BIT] = apply_error_q;
      end else if (addr == OCN_CFG_SNAPSHOT_CTRL_ADDR) begin
        data = 32'h0;
      end else if (addr == OCN_CFG_SNAPSHOT_STATUS_ADDR) begin
        data[OCN_SNAPSHOT_VALID_BIT] = snapshot_valid_q;
        data[31:OCN_SNAPSHOT_EPOCH_LSB] = snapshot_epoch_q;
      end else if (addr == OCN_CFG_APPLY_STATUS_ADDR) begin
        data[OCN_APPLY_STATUS_CANCELLED_BIT] = apply_cancelled_q;
        data[OCN_APPLY_STATUS_ERROR_BIT] = apply_error_q;
        data[31:OCN_APPLY_STATUS_EPOCH_LSB] = apply_epoch_q;
      end else if ((addr >= OCN_CFG_MST_CFG_BASE) &&
                   (addr < MST_CFG_END)) begin
        index = cfg_index(addr, OCN_CFG_MST_CFG_BASE);
        data = master_cfg_shadow_q[index];
      end else if ((addr >= OCN_CFG_ACL_BASE) &&
                   (addr < ACL_END)) begin
        index = cfg_index(addr, OCN_CFG_ACL_BASE);
        data = acl_allow_shadow_q[index][0];
      end else if ((addr >= OCN_CFG_DECERR_BASE) &&
                   (addr < DECERR_END)) begin
        index = cfg_index(addr, OCN_CFG_DECERR_BASE);
        data = snapshot_valid_q ? decerr_snapshot_q[index] : decerr_count_i[index];
      end else if ((addr >= OCN_CFG_CDCERR_BASE) &&
                   (addr < CDCERR_END)) begin
        index = cfg_index(addr, OCN_CFG_CDCERR_BASE);
        data = snapshot_valid_q ? cdc_error_snapshot_q[index] : cdc_error_count_i[index];
      end else if ((addr >= OCN_CFG_TARGET_REQ_BASE) &&
                   (addr < TARGET_REQ_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_REQ_BASE);
        data = snapshot_valid_q ? target_request_snapshot_q[index] : target_request_count_i[index];
      end else if ((addr >= OCN_CFG_TARGET_ERR_BASE) &&
                   (addr < TARGET_ERR_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_ERR_BASE);
        data = snapshot_valid_q ? target_error_snapshot_q[index] : target_error_count_i[index];
      end else if ((addr >= OCN_CFG_TARGET_OUT_BASE) &&
                   (addr < TARGET_OUT_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_OUT_BASE);
        data = snapshot_valid_q ? target_outstanding_snapshot_q[index] : target_outstanding_i[index];
      end else if ((addr >= OCN_CFG_TARGET_STAT_BASE) &&
                   (addr < TARGET_STAT_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_STAT_BASE);
        data[0] = snapshot_valid_q ? target_cdc_enabled_snapshot_q[index[TargetIndexWidth-1:0]] :
                                    target_cdc_enabled_i[index[TargetIndexWidth-1:0]];
      end else if ((addr >= OCN_CFG_TARGET_HWM_BASE) &&
                   (addr < TARGET_HWM_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_HWM_BASE);
        data = snapshot_valid_q ? target_fifo_hwm_snapshot_q[index] : target_fifo_hwm_i[index];
      end else if ((addr >= OCN_CFG_ACL_ALLOW_BASE) &&
                   (addr < ACL_ALLOW_END)) begin
        index = cfg_index(addr, OCN_CFG_ACL_ALLOW_BASE);
        master_index = int'(index) / AclWords;
        word_index = int'(index) % AclWords;
        data = acl_allow_shadow_q[master_index][word_index];
      end else if ((addr >= OCN_CFG_ACL_READ_BASE) &&
                   (addr < ACL_READ_END)) begin
        index = cfg_index(addr, OCN_CFG_ACL_READ_BASE);
        master_index = int'(index) / AclWords;
        word_index = int'(index) % AclWords;
        data = acl_read_shadow_q[master_index][word_index];
      end else if ((addr >= OCN_CFG_ACL_WRITE_BASE) &&
                   (addr < ACL_WRITE_END)) begin
        index = cfg_index(addr, OCN_CFG_ACL_WRITE_BASE);
        master_index = int'(index) / AclWords;
        word_index = int'(index) % AclWords;
        data = acl_write_shadow_q[master_index][word_index];
      end else if ((addr >= OCN_CFG_ACL_NONSECURE_BASE) &&
                   (addr < ACL_NONSECURE_END)) begin
        index = cfg_index(addr, OCN_CFG_ACL_NONSECURE_BASE);
        master_index = int'(index) / AclWords;
        word_index = int'(index) % AclWords;
        data = acl_nonsecure_shadow_q[master_index][word_index];
      end else if ((addr >= OCN_CFG_PERIPHERAL_REQ_BASE) &&
                   (addr < PERIPHERAL_REQ_END)) begin
        index = cfg_index(addr, OCN_CFG_PERIPHERAL_REQ_BASE);
        data = snapshot_valid_q ? peripheral_request_snapshot_q[index] : peripheral_request_count_i[index];
      end else if ((addr >= OCN_CFG_PERIPHERAL_ERR_BASE) &&
                   (addr < PERIPHERAL_ERR_END)) begin
        index = cfg_index(addr, OCN_CFG_PERIPHERAL_ERR_BASE);
        data = snapshot_valid_q ? peripheral_error_snapshot_q[index] : peripheral_error_count_i[index];
      end else if ((addr >= OCN_CFG_PERIPHERAL_INPUT_TX_BASE) &&
                   (addr < PERIPHERAL_INPUT_TX_END)) begin
        index = cfg_index(addr, OCN_CFG_PERIPHERAL_INPUT_TX_BASE);
        data = snapshot_valid_q ? peripheral_input_transaction_snapshot_q[index] :
                                  peripheral_input_transaction_count_i[index];
      end else if ((addr >= OCN_CFG_PERIPHERAL_INPUT_BEAT_BASE) &&
                   (addr < PERIPHERAL_INPUT_BEAT_END)) begin
        index = cfg_index(addr, OCN_CFG_PERIPHERAL_INPUT_BEAT_BASE);
        data = snapshot_valid_q ? peripheral_input_beat_snapshot_q[index] :
                                  peripheral_input_beat_count_i[index];
      end else if ((addr >= OCN_CFG_PERIPHERAL_OUTPUT_BEAT_BASE) &&
                   (addr < PERIPHERAL_OUTPUT_BEAT_END)) begin
        index = cfg_index(addr, OCN_CFG_PERIPHERAL_OUTPUT_BEAT_BASE);
        data = snapshot_valid_q ? peripheral_output_beat_snapshot_q[index] :
                                  peripheral_output_beat_count_i[index];
      end else if ((addr >= OCN_CFG_PERIPHERAL_WAIT_BASE) &&
                   (addr < PERIPHERAL_WAIT_END)) begin
        index = cfg_index(addr, OCN_CFG_PERIPHERAL_WAIT_BASE);
        data = snapshot_valid_q ? peripheral_wait_snapshot_q[index] : peripheral_wait_cycles_i[index];
      end else if ((addr >= OCN_CFG_PERIPHERAL_FIRST_ERROR_BASE) &&
                   (addr < PERIPHERAL_FIRST_ERROR_END)) begin
        index = cfg_index(addr, OCN_CFG_PERIPHERAL_FIRST_ERROR_BASE);
        data = snapshot_valid_q ? peripheral_first_error_snapshot_q[index] :
                                  peripheral_first_error_beat_i[index];
      end else if ((addr >= OCN_CFG_PERIPHERAL_RECOVERY_MAX_BASE) &&
                   (addr < PERIPHERAL_RECOVERY_MAX_END)) begin
        index = cfg_index(addr, OCN_CFG_PERIPHERAL_RECOVERY_MAX_BASE);
        data = snapshot_valid_q ? peripheral_recovery_max_snapshot_q[index] :
                                  peripheral_recovery_max_cycles_i[index];
      end else if ((addr >= OCN_CFG_PERIPHERAL_OVERFLOW_BASE) &&
                   (addr < PERIPHERAL_OVERFLOW_END)) begin
        index = cfg_index(addr, OCN_CFG_PERIPHERAL_OVERFLOW_BASE);
        data = snapshot_valid_q ? peripheral_overflow_snapshot_q[index] :
                                  peripheral_overflow_status_i[index];
      end else if ((addr >= OCN_CFG_PERIPHERAL_OUTSTANDING_BASE) &&
                   (addr < PERIPHERAL_OUTSTANDING_END)) begin
        index = cfg_index(addr, OCN_CFG_PERIPHERAL_OUTSTANDING_BASE);
        data = snapshot_valid_q ? peripheral_outstanding_snapshot_q[index] :
                                  peripheral_outstanding_i[index];
      end else if ((addr >= OCN_CFG_PERIPHERAL_OUTSTANDING_HWM_BASE) &&
                   (addr < PERIPHERAL_OUTSTANDING_HWM_END)) begin
        index = cfg_index(addr, OCN_CFG_PERIPHERAL_OUTSTANDING_HWM_BASE);
        data = snapshot_valid_q ? peripheral_outstanding_hwm_snapshot_q[index] :
                                  peripheral_outstanding_hwm_i[index];
      end else if ((addr >= OCN_CFG_PERIPHERAL_OUTSTANDING_CYCLES_BASE) &&
                   (addr < PERIPHERAL_OUTSTANDING_CYCLES_END)) begin
        index = cfg_index(addr, OCN_CFG_PERIPHERAL_OUTSTANDING_CYCLES_BASE);
        data = snapshot_valid_q ? peripheral_outstanding_cycles_snapshot_q[index] :
                                  peripheral_outstanding_cycles_i[index];
      end else if ((addr >= OCN_CFG_ISLAND_MISS_BASE) &&
                   (addr < ISLAND_MISS_END)) begin
        index = cfg_index(addr, OCN_CFG_ISLAND_MISS_BASE);
        data = snapshot_valid_q ? island_local_miss_snapshot_q[index] : island_local_miss_count_i[index];
      end else if ((addr >= OCN_CFG_ISLAND_TIMEOUT_BASE) &&
                   (addr < ISLAND_TIMEOUT_END)) begin
        index = cfg_index(addr, OCN_CFG_ISLAND_TIMEOUT_BASE);
        data = snapshot_valid_q ? island_timeout_snapshot_q[index] : island_timeout_count_i[index];
      end else if ((addr >= OCN_CFG_QOS_SOURCE_BASE) &&
                   (addr < QOS_SOURCE_END)) begin
        index = cfg_index(addr, OCN_CFG_QOS_SOURCE_BASE);
        data = qos_source_shadow_q[index];
      end else if ((addr >= OCN_CFG_QOS_TARGET_BASE) &&
                   (addr < QOS_TARGET_END)) begin
        index = cfg_index(addr, OCN_CFG_QOS_TARGET_BASE);
        data = qos_target_shadow_q[index];
      end else if ((addr >= OCN_CFG_QOS_AGING_BASE) &&
                   (addr < QOS_AGING_END)) begin
        index = cfg_index(addr, OCN_CFG_QOS_AGING_BASE);
        data = qos_aging_shadow_q[index];
      end else if ((addr >= OCN_CFG_QOS_GRANT_BASE) && (addr < QOS_GRANT_END)) begin
        index = cfg_index(addr, OCN_CFG_QOS_GRANT_BASE);
        data = snapshot_valid_q ? qos_grant_snapshot_q[index] : qos_grant_count_i[index];
      end else if ((addr >= OCN_CFG_QOS_GAP_BASE) && (addr < QOS_GAP_END)) begin
        index = cfg_index(addr, OCN_CFG_QOS_GAP_BASE);
        data = snapshot_valid_q ? qos_max_service_gap_snapshot_q[index] : qos_max_service_gap_i[index];
      end else if ((addr >= OCN_CFG_QOS_AGE_BASE) && (addr < QOS_AGE_END)) begin
        index = cfg_index(addr, OCN_CFG_QOS_AGE_BASE);
        data = snapshot_valid_q ? qos_max_age_snapshot_q[index] : qos_max_age_i[index];
      end else if ((addr >= OCN_CFG_QOS_PROMOTE_BASE) && (addr < QOS_PROMOTE_END)) begin
        index = cfg_index(addr, OCN_CFG_QOS_PROMOTE_BASE);
        data = snapshot_valid_q ? qos_promotion_snapshot_q[index] : qos_promotion_count_i[index];
      end else if ((addr >= OCN_CFG_QOS_BUDGET_BASE) && (addr < QOS_BUDGET_END)) begin
        index = cfg_index(addr, OCN_CFG_QOS_BUDGET_BASE);
        data = snapshot_valid_q ? qos_budget_blocked_snapshot_q[index] : qos_budget_blocked_cycles_i[index];
      end else if ((addr >= OCN_CFG_TARGET_COMPLETE_BASE) && (addr < TARGET_COMPLETE_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_COMPLETE_BASE);
        data = snapshot_valid_q ? target_completed_snapshot_q[index] : target_completed_count_i[index];
      end else if ((addr >= OCN_CFG_TARGET_OUT_HWM_BASE) && (addr < TARGET_OUT_HWM_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_OUT_HWM_BASE);
        data = snapshot_valid_q ? target_outstanding_hwm_snapshot_q[index] : target_outstanding_hwm_i[index];
      end else if ((addr >= OCN_CFG_TARGET_OUT_CYCLES_BASE) && (addr < TARGET_OUT_CYCLES_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_OUT_CYCLES_BASE);
        data = snapshot_valid_q ? target_outstanding_cycles_snapshot_q[index] : target_outstanding_cycles_i[index];
      end else if ((addr >= OCN_CFG_TARGET_CMD_STALL_BASE) && (addr < TARGET_CMD_STALL_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_CMD_STALL_BASE);
        data = snapshot_valid_q ? target_command_stall_snapshot_q[index] : target_command_stall_cycles_i[index];
      end else if ((addr >= OCN_CFG_TARGET_RESP_STALL_BASE) && (addr < TARGET_RESP_STALL_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_RESP_STALL_BASE);
        data = snapshot_valid_q ? target_response_stall_snapshot_q[index] : target_response_stall_cycles_i[index];
      end else if ((addr >= OCN_CFG_TARGET_OVERFLOW_BASE) && (addr < TARGET_OVERFLOW_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_OVERFLOW_BASE);
        data = snapshot_valid_q ? target_overflow_snapshot_q[index] : target_overflow_status_i[index];
      end else if ((addr >= OCN_CFG_MASTER_ACCEPT_BASE) && (addr < MASTER_ACCEPT_END)) begin
        index = cfg_index(addr, OCN_CFG_MASTER_ACCEPT_BASE);
        data = snapshot_valid_q ? master_accepted_snapshot_q[index] : master_accepted_count_i[index];
      end else if ((addr >= OCN_CFG_MASTER_COMPLETE_BASE) && (addr < MASTER_COMPLETE_END)) begin
        index = cfg_index(addr, OCN_CFG_MASTER_COMPLETE_BASE);
        data = snapshot_valid_q ? master_completed_snapshot_q[index] : master_completed_count_i[index];
      end else if ((addr >= OCN_CFG_MASTER_OUT_BASE) && (addr < MASTER_OUT_END)) begin
        index = cfg_index(addr, OCN_CFG_MASTER_OUT_BASE);
        data = snapshot_valid_q ? master_outstanding_snapshot_q[index] : master_outstanding_i[index];
      end else if ((addr >= OCN_CFG_MASTER_OUT_HWM_BASE) && (addr < MASTER_OUT_HWM_END)) begin
        index = cfg_index(addr, OCN_CFG_MASTER_OUT_HWM_BASE);
        data = snapshot_valid_q ? master_outstanding_hwm_snapshot_q[index] : master_outstanding_hwm_i[index];
      end else if ((addr >= OCN_CFG_MASTER_OUT_CYCLES_BASE) && (addr < MASTER_OUT_CYCLES_END)) begin
        index = cfg_index(addr, OCN_CFG_MASTER_OUT_CYCLES_BASE);
        data = snapshot_valid_q ? master_outstanding_cycles_snapshot_q[index] : master_outstanding_cycles_i[index];
      end else if ((addr >= OCN_CFG_MASTER_CMD_STALL_BASE) && (addr < MASTER_CMD_STALL_END)) begin
        index = cfg_index(addr, OCN_CFG_MASTER_CMD_STALL_BASE);
        data = snapshot_valid_q ? master_command_stall_snapshot_q[index] : master_command_stall_cycles_i[index];
      end else if ((addr >= OCN_CFG_MASTER_RESP_STALL_BASE) && (addr < MASTER_RESP_STALL_END)) begin
        index = cfg_index(addr, OCN_CFG_MASTER_RESP_STALL_BASE);
        data = snapshot_valid_q ? master_response_stall_snapshot_q[index] : master_response_stall_cycles_i[index];
      end else if ((addr >= OCN_CFG_MASTER_OVERFLOW_BASE) && (addr < MASTER_OVERFLOW_END)) begin
        index = cfg_index(addr, OCN_CFG_MASTER_OVERFLOW_BASE);
        data = snapshot_valid_q ? master_overflow_snapshot_q[index] : master_overflow_status_i[index];
      end else if ((addr >= OCN_CFG_MASTER_WAIT_CYCLES_BASE) && (addr < MASTER_WAIT_CYCLES_END)) begin
        index = cfg_index(addr, OCN_CFG_MASTER_WAIT_CYCLES_BASE);
        data = snapshot_valid_q ? master_command_wait_cycles_snapshot_q[index] :
                                  master_command_wait_cycles_i[index];
      end else if ((addr >= OCN_CFG_MASTER_WAIT_MAX_BASE) && (addr < MASTER_WAIT_MAX_END)) begin
        index = cfg_index(addr, OCN_CFG_MASTER_WAIT_MAX_BASE);
        data = snapshot_valid_q ? master_command_wait_max_snapshot_q[index] :
                                  master_command_wait_max_i[index];
      end else if ((addr >= OCN_CFG_MASTER_SERVICE_GAP_BASE) && (addr < MASTER_SERVICE_GAP_END)) begin
        index = cfg_index(addr, OCN_CFG_MASTER_SERVICE_GAP_BASE);
        data = snapshot_valid_q ? master_max_service_gap_snapshot_q[index] :
                                  master_max_service_gap_i[index];
      end else if (histogram_addr_valid(addr, OCN_CFG_MASTER_WAIT_HIST0_BASE, NumMasters)) begin
        address_offset = int'(addr) - int'(OCN_CFG_MASTER_WAIT_HIST0_BASE);
        hist_bin = address_offset >> 6;
        index = cfg_index(addr, OCN_CFG_MASTER_WAIT_HIST0_BASE + AddrWidth'(hist_bin * 16'h40));
        if (int'(index) < int'(NumMasters))
          data = snapshot_valid_q ? master_command_wait_histogram_snapshot_q[index][hist_bin] :
                                    master_command_wait_histogram_i[index][hist_bin];
      end else if ((addr >= OCN_CFG_TARGET_WAIT_CYCLES_BASE) && (addr < TARGET_WAIT_CYCLES_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_WAIT_CYCLES_BASE);
        data = snapshot_valid_q ? target_command_wait_cycles_snapshot_q[index] :
                                  target_command_wait_cycles_i[index];
      end else if ((addr >= OCN_CFG_TARGET_WAIT_MAX_BASE) && (addr < TARGET_WAIT_MAX_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_WAIT_MAX_BASE);
        data = snapshot_valid_q ? target_command_wait_max_snapshot_q[index] :
                                  target_command_wait_max_i[index];
      end else if ((addr >= OCN_CFG_TARGET_SERVICE_GAP_BASE) && (addr < TARGET_SERVICE_GAP_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_SERVICE_GAP_BASE);
        data = snapshot_valid_q ? target_max_service_gap_snapshot_q[index] :
                                  target_max_service_gap_i[index];
      end else if (histogram_addr_valid(addr, OCN_CFG_TARGET_WAIT_HIST0_BASE, NumTargets)) begin
        address_offset = int'(addr) - int'(OCN_CFG_TARGET_WAIT_HIST0_BASE);
        hist_bin = address_offset >> 6;
        index = cfg_index(addr, OCN_CFG_TARGET_WAIT_HIST0_BASE + AddrWidth'(hist_bin * 16'h40));
        if (int'(index) < int'(NumTargets))
          data = snapshot_valid_q ? target_command_wait_histogram_snapshot_q[index][hist_bin] :
                                    target_command_wait_histogram_i[index][hist_bin];
      end else if ((addr >= OCN_CFG_TARGET_CDC_FIFO_HWM_BASE) &&
                   (addr < TARGET_CDC_FIFO_HWM_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_CDC_FIFO_HWM_BASE);
        data = snapshot_valid_q ? target_cdc_fifo_hwm_snapshot_q[index] : target_cdc_fifo_hwm_i[index];
      end else if ((addr >= OCN_CFG_TARGET_CDC_SOURCE_WAIT_BASE) &&
                   (addr < TARGET_CDC_SOURCE_WAIT_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_CDC_SOURCE_WAIT_BASE);
        data = snapshot_valid_q ? target_cdc_source_wait_snapshot_q[index] :
                                  target_cdc_source_wait_cycles_i[index];
      end else if ((addr >= OCN_CFG_TARGET_CDC_OVERFLOW_BASE) &&
                   (addr < TARGET_CDC_OVERFLOW_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_CDC_OVERFLOW_BASE);
        data = snapshot_valid_q ? target_cdc_overflow_snapshot_q[index] :
                                  target_cdc_overflow_status_i[index];
      end else if ((addr >= OCN_CFG_TARGET_CDC_DEST_COMMAND_WAIT_BASE) &&
                   (addr < TARGET_CDC_DEST_COMMAND_WAIT_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_CDC_DEST_COMMAND_WAIT_BASE);
        data = snapshot_valid_q ? target_cdc_dest_command_wait_snapshot_q[index] :
                                  target_cdc_dest_command_wait_cycles_i[index];
      end else if ((addr >= OCN_CFG_TARGET_CDC_DEST_RESPONSE_WAIT_BASE) &&
                   (addr < TARGET_CDC_DEST_RESPONSE_WAIT_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_CDC_DEST_RESPONSE_WAIT_BASE);
        data = snapshot_valid_q ? target_cdc_dest_response_wait_snapshot_q[index] :
                                  target_cdc_dest_response_wait_cycles_i[index];
      end else if ((addr >= OCN_CFG_TARGET_CDC_CLOCK_ACTIVE_BASE) &&
                   (addr < TARGET_CDC_CLOCK_ACTIVE_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_CDC_CLOCK_ACTIVE_BASE);
        data = snapshot_valid_q ? target_cdc_clock_active_snapshot_q[index] :
                                  target_cdc_clock_active_status_i[index];
      end else if ((addr >= OCN_CFG_TARGET_CDC_CLEAR_PENDING_BASE) &&
                   (addr < TARGET_CDC_CLEAR_PENDING_END)) begin
        index = cfg_index(addr, OCN_CFG_TARGET_CDC_CLEAR_PENDING_BASE);
        data = snapshot_valid_q ? target_cdc_clear_pending_snapshot_q[index] :
                                  target_cdc_clear_pending_status_i[index];
      end
      read_data = data;
    end
  endfunction

  function automatic logic read_valid(input logic [AddrWidth-1:0] addr);
    read_valid = (addr == OCN_CFG_ID_ADDR) ||
                 (addr == OCN_CFG_VERSION_ADDR) ||
                 (addr == OCN_CFG_CTRL_ADDR) ||
                 (addr == OCN_CFG_STATUS_ADDR) ||
                 (addr == OCN_CFG_SNAPSHOT_CTRL_ADDR) ||
                 (addr == OCN_CFG_SNAPSHOT_STATUS_ADDR) ||
                 (addr == OCN_CFG_APPLY_STATUS_ADDR) ||
                 ((addr >= OCN_CFG_MST_CFG_BASE) &&
                  (addr < MST_CFG_END)) ||
                 ((addr >= OCN_CFG_ACL_BASE) &&
                  (addr < ACL_END)) ||
                 ((addr >= OCN_CFG_DECERR_BASE) &&
                  (addr < DECERR_END)) ||
                 ((addr >= OCN_CFG_CDCERR_BASE) &&
                  (addr < CDCERR_END)) ||
                 ((addr >= OCN_CFG_TARGET_REQ_BASE) &&
                  (addr < TARGET_REQ_END)) ||
                 ((addr >= OCN_CFG_TARGET_ERR_BASE) &&
                  (addr < TARGET_ERR_END)) ||
                 ((addr >= OCN_CFG_TARGET_OUT_BASE) &&
                  (addr < TARGET_OUT_END)) ||
                 ((addr >= OCN_CFG_TARGET_STAT_BASE) &&
                  (addr < TARGET_STAT_END)) ||
                 ((addr >= OCN_CFG_TARGET_HWM_BASE) &&
                  (addr < TARGET_HWM_END)) ||
                 ((addr >= OCN_CFG_ACL_ALLOW_BASE) &&
                  (addr < ACL_ALLOW_END)) ||
                 ((addr >= OCN_CFG_ACL_READ_BASE) &&
                  (addr < ACL_READ_END)) ||
                 ((addr >= OCN_CFG_ACL_WRITE_BASE) &&
                  (addr < ACL_WRITE_END)) ||
                 ((addr >= OCN_CFG_ACL_NONSECURE_BASE) &&
                  (addr < ACL_NONSECURE_END)) ||
                 ((addr >= OCN_CFG_PERIPHERAL_REQ_BASE) &&
                  (addr < PERIPHERAL_REQ_END)) ||
                 ((addr >= OCN_CFG_PERIPHERAL_ERR_BASE) &&
                  (addr < PERIPHERAL_ERR_END)) ||
                 ((addr >= OCN_CFG_PERIPHERAL_INPUT_TX_BASE) &&
                  (addr < PERIPHERAL_INPUT_TX_END)) ||
                 ((addr >= OCN_CFG_PERIPHERAL_INPUT_BEAT_BASE) &&
                  (addr < PERIPHERAL_INPUT_BEAT_END)) ||
                 ((addr >= OCN_CFG_PERIPHERAL_OUTPUT_BEAT_BASE) &&
                  (addr < PERIPHERAL_OUTPUT_BEAT_END)) ||
                 ((addr >= OCN_CFG_PERIPHERAL_WAIT_BASE) &&
                  (addr < PERIPHERAL_WAIT_END)) ||
                 ((addr >= OCN_CFG_PERIPHERAL_FIRST_ERROR_BASE) &&
                  (addr < PERIPHERAL_FIRST_ERROR_END)) ||
                 ((addr >= OCN_CFG_PERIPHERAL_RECOVERY_MAX_BASE) &&
                  (addr < PERIPHERAL_RECOVERY_MAX_END)) ||
                 ((addr >= OCN_CFG_PERIPHERAL_OVERFLOW_BASE) &&
                  (addr < PERIPHERAL_OVERFLOW_END)) ||
                 ((addr >= OCN_CFG_ISLAND_MISS_BASE) &&
                  (addr < ISLAND_MISS_END)) ||
                 ((addr >= OCN_CFG_ISLAND_TIMEOUT_BASE) &&
                  (addr < ISLAND_TIMEOUT_END)) ||
                 ((addr >= OCN_CFG_QOS_SOURCE_BASE) &&
                  (addr < QOS_SOURCE_END)) ||
                 ((addr >= OCN_CFG_QOS_TARGET_BASE) &&
                  (addr < QOS_TARGET_END)) ||
                 ((addr >= OCN_CFG_QOS_AGING_BASE) &&
                  (addr < QOS_AGING_END)) ||
                 ((addr >= OCN_CFG_QOS_GRANT_BASE) && (addr < QOS_GRANT_END)) ||
                 ((addr >= OCN_CFG_QOS_GAP_BASE) && (addr < QOS_GAP_END)) ||
                 ((addr >= OCN_CFG_QOS_AGE_BASE) && (addr < QOS_AGE_END)) ||
                 ((addr >= OCN_CFG_QOS_PROMOTE_BASE) && (addr < QOS_PROMOTE_END)) ||
                 ((addr >= OCN_CFG_QOS_BUDGET_BASE) && (addr < QOS_BUDGET_END)) ||
                 ((addr >= OCN_CFG_TARGET_COMPLETE_BASE) && (addr < TARGET_COMPLETE_END)) ||
                 ((addr >= OCN_CFG_TARGET_OUT_HWM_BASE) && (addr < TARGET_OUT_HWM_END)) ||
                 ((addr >= OCN_CFG_TARGET_OUT_CYCLES_BASE) && (addr < TARGET_OUT_CYCLES_END)) ||
                 ((addr >= OCN_CFG_TARGET_CMD_STALL_BASE) && (addr < TARGET_CMD_STALL_END)) ||
                 ((addr >= OCN_CFG_TARGET_RESP_STALL_BASE) && (addr < TARGET_RESP_STALL_END)) ||
                 ((addr >= OCN_CFG_TARGET_OVERFLOW_BASE) && (addr < TARGET_OVERFLOW_END)) ||
                 ((addr >= OCN_CFG_MASTER_ACCEPT_BASE) && (addr < MASTER_ACCEPT_END)) ||
                 ((addr >= OCN_CFG_MASTER_COMPLETE_BASE) && (addr < MASTER_COMPLETE_END)) ||
                 ((addr >= OCN_CFG_MASTER_OUT_BASE) && (addr < MASTER_OUT_END)) ||
                 ((addr >= OCN_CFG_MASTER_OUT_HWM_BASE) && (addr < MASTER_OUT_HWM_END)) ||
                 ((addr >= OCN_CFG_MASTER_OUT_CYCLES_BASE) && (addr < MASTER_OUT_CYCLES_END)) ||
                 ((addr >= OCN_CFG_MASTER_CMD_STALL_BASE) && (addr < MASTER_CMD_STALL_END)) ||
                 ((addr >= OCN_CFG_MASTER_RESP_STALL_BASE) && (addr < MASTER_RESP_STALL_END)) ||
                 ((addr >= OCN_CFG_MASTER_OVERFLOW_BASE) && (addr < MASTER_OVERFLOW_END)) ||
                 ((addr >= OCN_CFG_MASTER_WAIT_CYCLES_BASE) && (addr < MASTER_WAIT_CYCLES_END)) ||
                 ((addr >= OCN_CFG_MASTER_WAIT_MAX_BASE) && (addr < MASTER_WAIT_MAX_END)) ||
                 ((addr >= OCN_CFG_MASTER_SERVICE_GAP_BASE) && (addr < MASTER_SERVICE_GAP_END)) ||
                 histogram_addr_valid(addr, OCN_CFG_MASTER_WAIT_HIST0_BASE, NumMasters) ||
                 ((addr >= OCN_CFG_TARGET_WAIT_CYCLES_BASE) && (addr < TARGET_WAIT_CYCLES_END)) ||
                 ((addr >= OCN_CFG_TARGET_WAIT_MAX_BASE) && (addr < TARGET_WAIT_MAX_END)) ||
                 ((addr >= OCN_CFG_TARGET_SERVICE_GAP_BASE) && (addr < TARGET_SERVICE_GAP_END)) ||
                 histogram_addr_valid(addr, OCN_CFG_TARGET_WAIT_HIST0_BASE, NumTargets) ||
                 ((addr >= OCN_CFG_TARGET_CDC_FIFO_HWM_BASE) && (addr < TARGET_CDC_FIFO_HWM_END)) ||
                 ((addr >= OCN_CFG_TARGET_CDC_SOURCE_WAIT_BASE) && (addr < TARGET_CDC_SOURCE_WAIT_END)) ||
                 ((addr >= OCN_CFG_TARGET_CDC_OVERFLOW_BASE) && (addr < TARGET_CDC_OVERFLOW_END)) ||
                 ((addr >= OCN_CFG_TARGET_CDC_DEST_COMMAND_WAIT_BASE) &&
                  (addr < TARGET_CDC_DEST_COMMAND_WAIT_END)) ||
                 ((addr >= OCN_CFG_TARGET_CDC_DEST_RESPONSE_WAIT_BASE) &&
                  (addr < TARGET_CDC_DEST_RESPONSE_WAIT_END)) ||
                 ((addr >= OCN_CFG_TARGET_CDC_CLOCK_ACTIVE_BASE) &&
                  (addr < TARGET_CDC_CLOCK_ACTIVE_END)) ||
                 ((addr >= OCN_CFG_TARGET_CDC_CLEAR_PENDING_BASE) &&
                  (addr < TARGET_CDC_CLEAR_PENDING_END)) ||
                 ((addr >= OCN_CFG_PERIPHERAL_OUTSTANDING_BASE) &&
                  (addr < PERIPHERAL_OUTSTANDING_END)) ||
                 ((addr >= OCN_CFG_PERIPHERAL_OUTSTANDING_HWM_BASE) &&
                  (addr < PERIPHERAL_OUTSTANDING_HWM_END)) ||
                 ((addr >= OCN_CFG_PERIPHERAL_OUTSTANDING_CYCLES_BASE) &&
                  (addr < PERIPHERAL_OUTSTANDING_CYCLES_END));
  endfunction

  always_comb begin
    s_awready_o = !aw_pending_q && !bvalid_q;
    s_wready_o  = !w_pending_q && !bvalid_q;
    s_arready_o = !rvalid_q;
    s_bvalid_o  = bvalid_q;
    s_bresp_o   = bresp_q;
    s_rvalid_o  = rvalid_q;
    s_rdata_o   = rdata_q;
    s_rresp_o   = rresp_q;
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    logic [AddrWidth-1:0] index;
    logic [31:0] masked_data;
    logic cancel_apply;
    int unsigned master_index;
    int unsigned word_index;
    if (!rst_ni) begin
      awaddr_q             <= '0;
      aw_pending_q         <= 1'b0;
      wdata_q              <= '0;
      wstrb_q              <= '0;
      w_pending_q          <= 1'b0;
      bvalid_q             <= 1'b0;
      bresp_q              <= RESP_OKAY;
      rvalid_q             <= 1'b0;
      rdata_q              <= '0;
      rresp_q              <= RESP_OKAY;
      fabric_enable_o      <= FabricEnableReset;
      quiesce_o            <= 1'b0;
      apply_requested_q    <= 1'b0;
      apply_cancelled_q    <= 1'b0;
      apply_error_q        <= 1'b0;
      apply_epoch_q        <= '0;
      cfg_apply_pulse_o    <= 1'b0;
      counter_clear_pulse_o <= 1'b0;
      master_cfg_q         <= '0;
      master_cfg_shadow_q  <= '0;
      acl_allow_q          <= pack_acl_reset(AclReset);
      acl_read_q           <= pack_acl_reset(AclReset);
      acl_write_q          <= pack_acl_reset(AclReset);
      acl_nonsecure_q      <= pack_acl_reset(AclReset);
      acl_allow_shadow_q   <= pack_acl_reset(AclReset);
      acl_read_shadow_q    <= pack_acl_reset(AclReset);
      acl_write_shadow_q   <= pack_acl_reset(AclReset);
      acl_nonsecure_shadow_q <= pack_acl_reset(AclReset);
      qos_source_q          <= '0;
      qos_source_shadow_q   <= '0;
      qos_target_q          <= '0;
      qos_target_shadow_q   <= '0;
      qos_aging_q           <= '0;
      qos_aging_shadow_q    <= '0;
      snapshot_valid_q      <= 1'b0;
      snapshot_epoch_q      <= '0;
      decerr_snapshot_q     <= '0;
      cdc_error_snapshot_q  <= '0;
      target_request_snapshot_q <= '0;
      target_error_snapshot_q <= '0;
      target_outstanding_snapshot_q <= '0;
      target_fifo_hwm_snapshot_q <= '0;
      target_cdc_enabled_snapshot_q <= '0;
      peripheral_request_snapshot_q <= '0;
      peripheral_error_snapshot_q <= '0;
      peripheral_input_transaction_snapshot_q <= '0;
      peripheral_input_beat_snapshot_q <= '0;
      peripheral_output_beat_snapshot_q <= '0;
      peripheral_wait_snapshot_q <= '0;
      peripheral_first_error_snapshot_q <= '0;
      peripheral_recovery_max_snapshot_q <= '0;
      peripheral_overflow_snapshot_q <= '0;
      peripheral_outstanding_snapshot_q <= '0;
      peripheral_outstanding_hwm_snapshot_q <= '0;
      peripheral_outstanding_cycles_snapshot_q <= '0;
      island_local_miss_snapshot_q <= '0;
      island_timeout_snapshot_q <= '0;
      qos_grant_snapshot_q <= '0;
      qos_max_service_gap_snapshot_q <= '0;
      qos_max_age_snapshot_q <= '0;
      qos_promotion_snapshot_q <= '0;
      qos_budget_blocked_snapshot_q <= '0;
      target_completed_snapshot_q <= '0;
      target_outstanding_hwm_snapshot_q <= '0;
      target_outstanding_cycles_snapshot_q <= '0;
      target_command_stall_snapshot_q <= '0;
      target_response_stall_snapshot_q <= '0;
      target_overflow_snapshot_q <= '0;
      master_accepted_snapshot_q <= '0;
      master_completed_snapshot_q <= '0;
      master_outstanding_snapshot_q <= '0;
      master_outstanding_hwm_snapshot_q <= '0;
      master_outstanding_cycles_snapshot_q <= '0;
      master_command_stall_snapshot_q <= '0;
      master_response_stall_snapshot_q <= '0;
      master_overflow_snapshot_q <= '0;
      master_command_wait_cycles_snapshot_q <= '0;
      master_command_wait_max_snapshot_q <= '0;
      master_max_service_gap_snapshot_q <= '0;
      master_command_wait_histogram_snapshot_q <= '0;
      target_command_wait_cycles_snapshot_q <= '0;
      target_command_wait_max_snapshot_q <= '0;
      target_max_service_gap_snapshot_q <= '0;
      target_command_wait_histogram_snapshot_q <= '0;
      target_cdc_fifo_hwm_snapshot_q <= '0;
      target_cdc_source_wait_snapshot_q <= '0;
      target_cdc_dest_command_wait_snapshot_q <= '0;
      target_cdc_dest_response_wait_snapshot_q <= '0;
      target_cdc_clock_active_snapshot_q <= '0;
      target_cdc_clear_pending_snapshot_q <= '0;
      target_cdc_overflow_snapshot_q <= '0;
    end else begin
      cancel_apply         = 1'b0;
      cfg_apply_pulse_o     <= 1'b0;
      counter_clear_pulse_o <= 1'b0;

      if (s_awvalid_i && s_awready_o) begin
        awaddr_q     <= s_awaddr_i;
        aw_pending_q <= 1'b1;
      end
      if (s_wvalid_i && s_wready_o) begin
        wdata_q     <= s_wdata_i;
        wstrb_q     <= s_wstrb_i;
        w_pending_q <= 1'b1;
      end
      if (bvalid_q && s_bready_i) begin
        bvalid_q <= 1'b0;
      end
      if (rvalid_q && s_rready_i) begin
        rvalid_q <= 1'b0;
      end
      if (s_arvalid_i && s_arready_o) begin
        rdata_q  <= read_data(s_araddr_i);
        rresp_q  <= read_valid(s_araddr_i) ? RESP_OKAY : RESP_SLVERR;
        rvalid_q <= 1'b1;
      end

      if (aw_pending_q && w_pending_q && !bvalid_q) begin
        bresp_q      <= RESP_OKAY;
        aw_pending_q <= 1'b0;
        w_pending_q  <= 1'b0;
        bvalid_q     <= 1'b1;
        masked_data  = wdata_q;

        if (awaddr_q == OCN_CFG_CTRL_ADDR) begin
          if (byte_enabled(wstrb_q, OCN_CTRL_FABRIC_ENABLE_BIT)) begin
            fabric_enable_o <= masked_data[OCN_CTRL_FABRIC_ENABLE_BIT];
          end
          if (byte_enabled(wstrb_q, OCN_CTRL_QUIESCE_BIT)) begin
            quiesce_o <= masked_data[OCN_CTRL_QUIESCE_BIT];
          end
          if (byte_enabled(wstrb_q, OCN_CTRL_CLEAR_APPLY_STATUS_BIT) &&
              masked_data[OCN_CTRL_CLEAR_APPLY_STATUS_BIT]) begin
            apply_cancelled_q <= 1'b0;
            apply_error_q <= 1'b0;
          end
          if (byte_enabled(wstrb_q, OCN_CTRL_CANCEL_APPLY_BIT) &&
              masked_data[OCN_CTRL_CANCEL_APPLY_BIT]) begin
            cancel_apply = 1'b1;
            apply_requested_q <= 1'b0;
            apply_cancelled_q <= 1'b1;
          end else if (byte_enabled(wstrb_q, OCN_CTRL_APPLY_BIT) &&
                       masked_data[OCN_CTRL_APPLY_BIT]) begin
            if (apply_requested_q) apply_error_q <= 1'b1;
            else if (!shadow_configuration_valid()) apply_error_q <= 1'b1;
            else apply_requested_q <= 1'b1;
          end
        end else if (awaddr_q == OCN_CFG_COUNTER_CLR_ADDR) begin
          if (|wstrb_q && |masked_data) begin
            counter_clear_pulse_o <= 1'b1;
          end
        end else if (awaddr_q == OCN_CFG_SNAPSHOT_CTRL_ADDR) begin
          if (byte_enabled(wstrb_q, OCN_SNAPSHOT_RELEASE_BIT) &&
              masked_data[OCN_SNAPSHOT_RELEASE_BIT]) begin
            snapshot_valid_q <= 1'b0;
          end else if (byte_enabled(wstrb_q, OCN_SNAPSHOT_CAPTURE_BIT) &&
                       masked_data[OCN_SNAPSHOT_CAPTURE_BIT]) begin
            snapshot_valid_q <= 1'b1;
            snapshot_epoch_q <= snapshot_epoch_q + 1'b1;
            decerr_snapshot_q <= decerr_count_i;
            cdc_error_snapshot_q <= cdc_error_count_i;
            target_request_snapshot_q <= target_request_count_i;
            target_error_snapshot_q <= target_error_count_i;
            target_outstanding_snapshot_q <= target_outstanding_i;
            target_fifo_hwm_snapshot_q <= target_fifo_hwm_i;
            target_cdc_enabled_snapshot_q <= target_cdc_enabled_i;
            target_cdc_fifo_hwm_snapshot_q <= target_cdc_fifo_hwm_i;
            target_cdc_source_wait_snapshot_q <= target_cdc_source_wait_cycles_i;
            target_cdc_dest_command_wait_snapshot_q <= target_cdc_dest_command_wait_cycles_i;
            target_cdc_dest_response_wait_snapshot_q <= target_cdc_dest_response_wait_cycles_i;
            target_cdc_clock_active_snapshot_q <= target_cdc_clock_active_status_i;
            target_cdc_clear_pending_snapshot_q <= target_cdc_clear_pending_status_i;
            target_cdc_overflow_snapshot_q <= target_cdc_overflow_status_i;
            peripheral_request_snapshot_q <= peripheral_request_count_i;
            peripheral_error_snapshot_q <= peripheral_error_count_i;
            peripheral_input_transaction_snapshot_q <= peripheral_input_transaction_count_i;
            peripheral_input_beat_snapshot_q <= peripheral_input_beat_count_i;
            peripheral_output_beat_snapshot_q <= peripheral_output_beat_count_i;
            peripheral_wait_snapshot_q <= peripheral_wait_cycles_i;
            peripheral_first_error_snapshot_q <= peripheral_first_error_beat_i;
            peripheral_recovery_max_snapshot_q <= peripheral_recovery_max_cycles_i;
            peripheral_overflow_snapshot_q <= peripheral_overflow_status_i;
            peripheral_outstanding_snapshot_q <= peripheral_outstanding_i;
            peripheral_outstanding_hwm_snapshot_q <= peripheral_outstanding_hwm_i;
            peripheral_outstanding_cycles_snapshot_q <= peripheral_outstanding_cycles_i;
            island_local_miss_snapshot_q <= island_local_miss_count_i;
            island_timeout_snapshot_q <= island_timeout_count_i;
            qos_grant_snapshot_q <= qos_grant_count_i;
            qos_max_service_gap_snapshot_q <= qos_max_service_gap_i;
            qos_max_age_snapshot_q <= qos_max_age_i;
            qos_promotion_snapshot_q <= qos_promotion_count_i;
            qos_budget_blocked_snapshot_q <= qos_budget_blocked_cycles_i;
            target_completed_snapshot_q <= target_completed_count_i;
            target_outstanding_hwm_snapshot_q <= target_outstanding_hwm_i;
            target_outstanding_cycles_snapshot_q <= target_outstanding_cycles_i;
            target_command_stall_snapshot_q <= target_command_stall_cycles_i;
            target_response_stall_snapshot_q <= target_response_stall_cycles_i;
            target_overflow_snapshot_q <= target_overflow_status_i;
            master_accepted_snapshot_q <= master_accepted_count_i;
            master_completed_snapshot_q <= master_completed_count_i;
            master_outstanding_snapshot_q <= master_outstanding_i;
            master_outstanding_hwm_snapshot_q <= master_outstanding_hwm_i;
            master_outstanding_cycles_snapshot_q <= master_outstanding_cycles_i;
            master_command_stall_snapshot_q <= master_command_stall_cycles_i;
            master_response_stall_snapshot_q <= master_response_stall_cycles_i;
            master_overflow_snapshot_q <= master_overflow_status_i;
            master_command_wait_cycles_snapshot_q <= master_command_wait_cycles_i;
            master_command_wait_max_snapshot_q <= master_command_wait_max_i;
            master_max_service_gap_snapshot_q <= master_max_service_gap_i;
            master_command_wait_histogram_snapshot_q <= master_command_wait_histogram_i;
            target_command_wait_cycles_snapshot_q <= target_command_wait_cycles_i;
            target_command_wait_max_snapshot_q <= target_command_wait_max_i;
            target_max_service_gap_snapshot_q <= target_max_service_gap_i;
            target_command_wait_histogram_snapshot_q <= target_command_wait_histogram_i;
          end
        end else if ((awaddr_q >= OCN_CFG_MST_CFG_BASE) &&
                     (awaddr_q < MST_CFG_END)) begin
          index = cfg_index(awaddr_q, OCN_CFG_MST_CFG_BASE);
          for (int unsigned byte_index = 0; byte_index < 4; byte_index++) begin
            if (wstrb_q[byte_index]) begin
              master_cfg_shadow_q[index][byte_index * 8 +: 8] <=
                  wdata_q[byte_index * 8 +: 8];
            end
          end
          if (wstrb_q[0]) acl_write_shadow_q[index][0][7:0] <= wdata_q[7:0];
          if (wstrb_q[1]) acl_read_shadow_q[index][0][7:0] <= wdata_q[15:8];
          if (wstrb_q[2]) acl_nonsecure_shadow_q[index][0][7:0] <= wdata_q[23:16];
        end else if ((awaddr_q >= OCN_CFG_ACL_BASE) &&
                     (awaddr_q < ACL_END)) begin
          index = cfg_index(awaddr_q, OCN_CFG_ACL_BASE);
          for (int unsigned byte_index = 0; byte_index < 4; byte_index++) begin
            if (wstrb_q[byte_index]) begin
              acl_allow_shadow_q[index][0][byte_index * 8 +: 8] <=
                  wdata_q[byte_index * 8 +: 8];
            end
          end
        end else if ((awaddr_q >= OCN_CFG_ACL_ALLOW_BASE) &&
                     (awaddr_q < ACL_ALLOW_END)) begin
          index = cfg_index(awaddr_q, OCN_CFG_ACL_ALLOW_BASE);
          master_index = int'(index) / AclWords;
          word_index = int'(index) % AclWords;
          for (int unsigned byte_index = 0; byte_index < 4; byte_index++) begin
            if (wstrb_q[byte_index]) begin
              acl_allow_shadow_q[master_index][word_index][byte_index * 8 +: 8] <=
                  wdata_q[byte_index * 8 +: 8];
            end
          end
        end else if ((awaddr_q >= OCN_CFG_ACL_READ_BASE) &&
                     (awaddr_q < ACL_READ_END)) begin
          index = cfg_index(awaddr_q, OCN_CFG_ACL_READ_BASE);
          master_index = int'(index) / AclWords;
          word_index = int'(index) % AclWords;
          for (int unsigned byte_index = 0; byte_index < 4; byte_index++) begin
            if (wstrb_q[byte_index]) begin
              acl_read_shadow_q[master_index][word_index][byte_index * 8 +: 8] <=
                  wdata_q[byte_index * 8 +: 8];
            end
          end
        end else if ((awaddr_q >= OCN_CFG_ACL_WRITE_BASE) &&
                     (awaddr_q < ACL_WRITE_END)) begin
          index = cfg_index(awaddr_q, OCN_CFG_ACL_WRITE_BASE);
          master_index = int'(index) / AclWords;
          word_index = int'(index) % AclWords;
          for (int unsigned byte_index = 0; byte_index < 4; byte_index++) begin
            if (wstrb_q[byte_index]) begin
              acl_write_shadow_q[master_index][word_index][byte_index * 8 +: 8] <=
                  wdata_q[byte_index * 8 +: 8];
            end
          end
        end else if ((awaddr_q >= OCN_CFG_ACL_NONSECURE_BASE) &&
                     (awaddr_q < ACL_NONSECURE_END)) begin
          index = cfg_index(awaddr_q, OCN_CFG_ACL_NONSECURE_BASE);
          master_index = int'(index) / AclWords;
          word_index = int'(index) % AclWords;
          for (int unsigned byte_index = 0; byte_index < 4; byte_index++) begin
            if (wstrb_q[byte_index]) begin
              acl_nonsecure_shadow_q[master_index][word_index][byte_index * 8 +: 8] <=
                  wdata_q[byte_index * 8 +: 8];
            end
          end
        end else if ((awaddr_q >= OCN_CFG_QOS_SOURCE_BASE) &&
                     (awaddr_q < QOS_SOURCE_END)) begin
          index = cfg_index(awaddr_q, OCN_CFG_QOS_SOURCE_BASE);
          for (int unsigned byte_index = 0; byte_index < 4; byte_index++) begin
            if (wstrb_q[byte_index]) qos_source_shadow_q[index][byte_index * 8 +: 8] <=
                wdata_q[byte_index * 8 +: 8];
          end
        end else if ((awaddr_q >= OCN_CFG_QOS_TARGET_BASE) &&
                     (awaddr_q < QOS_TARGET_END)) begin
          index = cfg_index(awaddr_q, OCN_CFG_QOS_TARGET_BASE);
          for (int unsigned byte_index = 0; byte_index < 4; byte_index++) begin
            if (wstrb_q[byte_index]) qos_target_shadow_q[index][byte_index * 8 +: 8] <=
                wdata_q[byte_index * 8 +: 8];
          end
        end else if ((awaddr_q >= OCN_CFG_QOS_AGING_BASE) &&
                     (awaddr_q < QOS_AGING_END)) begin
          index = cfg_index(awaddr_q, OCN_CFG_QOS_AGING_BASE);
          for (int unsigned byte_index = 0; byte_index < 4; byte_index++) begin
            if (wstrb_q[byte_index]) qos_aging_shadow_q[index][byte_index * 8 +: 8] <=
                wdata_q[byte_index * 8 +: 8];
          end
        end else begin
          bresp_q <= RESP_SLVERR;
        end
      end

      if (apply_requested_q && fabric_idle_i && !cancel_apply) begin
        master_cfg_q      <= master_cfg_shadow_q;
        acl_allow_q       <= acl_allow_shadow_q;
        acl_read_q        <= acl_read_shadow_q;
        acl_write_q       <= acl_write_shadow_q;
        acl_nonsecure_q   <= acl_nonsecure_shadow_q;
        qos_source_q      <= qos_source_shadow_q;
        qos_target_q      <= qos_target_shadow_q;
        qos_aging_q       <= qos_aging_shadow_q;
        apply_requested_q <= 1'b0;
        apply_epoch_q     <= apply_epoch_q + 1'b1;
        cfg_apply_pulse_o <= 1'b1;
      end
    end
  end

  assign master_cfg_o        = master_cfg_q;
  for (genvar master = 0; master < NumMasters; master++) begin : gen_region_outputs
    assign acl_mask_o[master] = acl_allow_q[master][0];
    assign acl_mask_shadow_o[master] = acl_allow_shadow_q[master][0];
    for (genvar region = 0; region < NumRegions; region++) begin : gen_region
      localparam int unsigned Word = region / 32;
      localparam int unsigned Bit = region % 32;
      assign acl_allow_regions_o[master][region] = acl_allow_q[master][Word][Bit];
      assign acl_read_regions_o[master][region] = acl_read_q[master][Word][Bit];
      assign acl_write_regions_o[master][region] = acl_write_q[master][Word][Bit];
      assign acl_nonsecure_regions_o[master][region] = acl_nonsecure_q[master][Word][Bit];
    end
  end
  assign master_cfg_shadow_o = master_cfg_shadow_q;
  assign qos_source_cfg_o = qos_source_q;
  assign qos_target_cfg_o = qos_target_q;
  assign qos_aging_cfg_o = qos_aging_q;

endmodule
