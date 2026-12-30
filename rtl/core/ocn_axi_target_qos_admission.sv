// Target-local QoS admission placed before the shared xbar.  PULP's xbar
// owns the physical target mux, so this module retains independent source
// command channels until it has selected one requester per decoded target.
// It never changes IDs or data/response channels.
module ocn_axi_target_qos_admission #(
  parameter int unsigned NumSources = 3,
  parameter int unsigned NumTargets = 1,
  parameter int unsigned NumRegions = 1,
  parameter int unsigned AddrWidth = 32,
  // AXI permits W before AW.  When normal QoS is active, retain early W
  // beats locally until their source receives an admitted AW permit.
  parameter int unsigned WBufferDepth = 16,
  // Opt-in command persistence for independently-clocked ingress paths.
  // Legacy flat users retain the original combinational admission behavior.
  parameter bit EnableCommandHold = 1'b0,
  // When disabled, a newly accepted command is retained for at least one
  // fabric cycle before it becomes an arbitration candidate.
  parameter bit CommandHoldFallThrough = 1'b1,
  parameter int unsigned CommandHoldCycles = 0,
  parameter bit HoldNonP0Only = 1'b0,
  // Simulation can reduce the free-running telemetry-counter width to
  // exercise wrap behavior.  The CSR-facing ports intentionally remain
  // 32-bit and are zero-extended, preserving the production ABI.
  parameter int unsigned TelemetryCounterWidth = 32,
  parameter int unsigned SourceIdxWidth = (NumSources > 1) ? $clog2(NumSources) : 1,
  parameter int unsigned TargetIdxWidth = (NumTargets > 1) ? $clog2(NumTargets) : 1
) (
  input logic clk_i,
  input logic rst_ni,
  // Clears telemetry only; it does not discard accepted AXI work or disturb
  // arbiter, token, permit, or W-FIFO state.
  input logic counter_clear_i,
  // target_cfg[31] enables normal QoS and [7:0] bounds consecutive P0 grants.
  input logic [NumSources-1:0][1:0] source_priority_i,
  // source_cfg[15:8] is a token quota and [31:24] its refill period in
  // eligible cycles.  A zero quota leaves the source unbudgeted.
  input logic [NumSources-1:0][31:0] source_cfg_i,
  input logic [NumTargets-1:0][31:0] target_cfg_i,
  // aging_cfg packs absolute eligible-cycle thresholds: P3->P2 [9:0],
  // P2->P1 [19:10], P1->P0 [29:20], and maximum promotions [31:30].
  input logic [NumTargets-1:0][31:0] aging_cfg_i,
  input logic [NumRegions-1:0][AddrWidth-1:0] region_start_i,
  input logic [NumRegions-1:0][AddrWidth-1:0] region_end_i,
  input logic [NumRegions-1:0][TargetIdxWidth-1:0] region_target_i,
  AXI_BUS.Slave axi_in [NumSources-1:0],
  AXI_BUS.Master axi_out [NumSources-1:0],
  output logic [NumTargets-1:0][31:0] grant_count_o,
  output logic [NumTargets-1:0][31:0] max_service_gap_o,
  output logic [NumTargets-1:0][31:0] max_age_o,
  output logic [NumSources-1:0][31:0] promotion_count_o,
  output logic [NumSources-1:0][31:0] budget_blocked_cycles_o
);

  logic [NumSources-1:0] aw_mapped, ar_mapped;
  logic [NumSources-1:0][TargetIdxWidth-1:0] aw_target, ar_target;
  logic [NumSources-1:0] aw_allow, ar_allow;
  logic [NumSources-1:0] aw_valid, aw_ready, ar_valid, ar_ready, w_valid, w_ready, w_last;
  logic [NumSources-1:0][$bits(axi_in[0].w_data)-1:0] w_data;
  logic [NumSources-1:0][$bits(axi_in[0].w_strb)-1:0] w_strb;
  logic [NumSources-1:0][$bits(axi_in[0].w_user)-1:0] w_user;
  logic [NumSources-1:0][AddrWidth-1:0] aw_addr, ar_addr;
  logic [NumTargets-1:0][SourceIdxWidth-1:0] rr_aw_q, rr_ar_q;
  logic [NumTargets-1:0][7:0] p0_grants_q;
  logic [NumTargets-1:0][31:0] service_gap_q;
  logic [NumSources-1:0][15:0] aw_age_q, ar_age_q;
  logic [NumSources-1:0][7:0] budget_tokens_q, budget_refill_q;
  logic [NumSources-1:0][7:0] budget_quota_q;
  logic [NumSources-1:0][7:0] write_permit_q;
  // CDC ingress commands need persistence at the arbitration point.  Without
  // these one-entry queues, sources that arrive on different fabric cycles
  // never contend, making priority, aging and token policy ineffective for
  // the normal asynchronous multi-master topology.
  logic [NumSources-1:0] aw_pending_q, ar_pending_q;
  localparam int unsigned CommandHoldWidth = (CommandHoldCycles > 0) ? $clog2(CommandHoldCycles + 1) : 1;
  logic [NumSources-1:0][CommandHoldWidth-1:0] aw_hold_q, ar_hold_q;
  logic [NumSources-1:0] aw_queue_push, aw_queue_pop, ar_queue_push, ar_queue_pop;
  logic [NumSources-1:0][$bits(axi_in[0].aw_id)-1:0] aw_id_q;
  logic [NumSources-1:0][$bits(axi_in[0].aw_addr)-1:0] aw_addr_q;
  logic [NumSources-1:0][$bits(axi_in[0].aw_len)-1:0] aw_len_q;
  logic [NumSources-1:0][$bits(axi_in[0].aw_size)-1:0] aw_size_q;
  logic [NumSources-1:0][$bits(axi_in[0].aw_burst)-1:0] aw_burst_q;
  logic [NumSources-1:0][$bits(axi_in[0].aw_lock)-1:0] aw_lock_q;
  logic [NumSources-1:0][$bits(axi_in[0].aw_cache)-1:0] aw_cache_q;
  logic [NumSources-1:0][$bits(axi_in[0].aw_prot)-1:0] aw_prot_q;
  logic [NumSources-1:0][$bits(axi_in[0].aw_qos)-1:0] aw_qos_q;
  logic [NumSources-1:0][$bits(axi_in[0].aw_region)-1:0] aw_region_q;
  logic [NumSources-1:0][$bits(axi_in[0].aw_atop)-1:0] aw_atop_q;
  logic [NumSources-1:0][$bits(axi_in[0].aw_user)-1:0] aw_user_q;
  logic [NumSources-1:0][$bits(axi_in[0].ar_id)-1:0] ar_id_q;
  logic [NumSources-1:0][$bits(axi_in[0].ar_addr)-1:0] ar_addr_q;
  logic [NumSources-1:0][$bits(axi_in[0].ar_len)-1:0] ar_len_q;
  logic [NumSources-1:0][$bits(axi_in[0].ar_size)-1:0] ar_size_q;
  logic [NumSources-1:0][$bits(axi_in[0].ar_burst)-1:0] ar_burst_q;
  logic [NumSources-1:0][$bits(axi_in[0].ar_lock)-1:0] ar_lock_q;
  logic [NumSources-1:0][$bits(axi_in[0].ar_cache)-1:0] ar_cache_q;
  logic [NumSources-1:0][$bits(axi_in[0].ar_prot)-1:0] ar_prot_q;
  logic [NumSources-1:0][$bits(axi_in[0].ar_qos)-1:0] ar_qos_q;
  logic [NumSources-1:0][$bits(axi_in[0].ar_region)-1:0] ar_region_q;
  logic [NumSources-1:0][$bits(axi_in[0].ar_user)-1:0] ar_user_q;
  logic [NumSources-1:0] budget_available;
  logic [NumSources-1:0][1:0] aw_effective_priority, ar_effective_priority;
  logic qos_any_enabled;
  localparam int unsigned WBufferPtrWidth = (WBufferDepth > 1) ? $clog2(WBufferDepth) : 1;
  localparam int unsigned WBufferCountWidth = $clog2(WBufferDepth + 1);
  logic [NumSources-1:0][WBufferDepth-1:0][$bits(axi_in[0].w_data)-1:0] w_data_q;
  logic [NumSources-1:0][WBufferDepth-1:0][$bits(axi_in[0].w_strb)-1:0] w_strb_q;
  logic [NumSources-1:0][WBufferDepth-1:0][$bits(axi_in[0].w_user)-1:0] w_user_q;
  logic [NumSources-1:0][WBufferDepth-1:0] w_last_q;
  logic [NumSources-1:0][WBufferPtrWidth-1:0] w_rd_ptr_q, w_wr_ptr_q;
  logic [NumSources-1:0][WBufferCountWidth-1:0] w_count_q;
  logic [NumSources-1:0] w_buffer_push, w_buffer_pop, w_buffer_pop_last;
  localparam logic [31:0] TelemetryCounterMask =
      (TelemetryCounterWidth >= 32) ? 32'hffff_ffff : ((32'h1 << TelemetryCounterWidth) - 1'b1);

  function automatic logic [31:0] telemetry_increment(input logic [31:0] value);
    telemetry_increment = (value + 32'd1) & TelemetryCounterMask;
  endfunction

  function automatic logic [31:0] telemetry_add(
    input logic [31:0] value,
    input logic [1:0] increment
  );
    telemetry_add = (value + increment) & TelemetryCounterMask;
  endfunction

  initial begin
    if ((TelemetryCounterWidth == 0) || (TelemetryCounterWidth > 32))
      $fatal(1, "TelemetryCounterWidth must be in 1..32");
  end

  function automatic logic target_qos_enabled(input int unsigned target);
    target_qos_enabled = target_cfg_i[target][31];
  endfunction

  function automatic logic [TargetIdxWidth-1:0] target_for_addr(input logic [AddrWidth-1:0] address);
    begin
      target_for_addr = '0;
      for (int unsigned region = 0; region < NumRegions; region++) begin
        if ((address >= region_start_i[region]) && (address < region_end_i[region]))
          target_for_addr = region_target_i[region];
      end
    end
  endfunction

  always_comb begin
    qos_any_enabled = 1'b0;
    for (int unsigned target = 0; target < NumTargets; target++) begin
      qos_any_enabled |= target_qos_enabled(target);
    end
  end

  function automatic logic [1:0] effective_priority(
    input logic [1:0] base_priority,
    input logic [15:0] age,
    input logic [31:0] aging_cfg
  );
    logic [1:0] result;
    logic [1:0] promotions;
    begin
      result = base_priority;
      promotions = '0;
      if ((result != 0) && (aging_cfg[9:0] != 0) && (age >= aging_cfg[9:0]) &&
          (promotions < aging_cfg[31:30])) begin result = result - 1'b1; promotions = promotions + 1'b1; end
      if ((result != 0) && (aging_cfg[19:10] != 0) && (age >= aging_cfg[19:10]) &&
          (promotions < aging_cfg[31:30])) begin result = result - 1'b1; promotions = promotions + 1'b1; end
      if ((result != 0) && (aging_cfg[29:20] != 0) && (age >= aging_cfg[29:20]) &&
          (promotions < aging_cfg[31:30])) begin result = result - 1'b1; end
      effective_priority = result;
    end
  endfunction

  always_comb begin
    aw_mapped = '0;
    ar_mapped = '0;
    aw_target = '0;
    ar_target = '0;
    for (int unsigned source = 0; source < NumSources; source++) begin
      for (int unsigned region = 0; region < NumRegions; region++) begin
        if ((aw_addr[source] >= region_start_i[region]) &&
            (aw_addr[source] < region_end_i[region]) &&
            (int'(region_target_i[region]) < NumTargets)) begin
          aw_mapped[source] = 1'b1;
          aw_target[source] = TargetIdxWidth'(region_target_i[region]);
        end
        if ((ar_addr[source] >= region_start_i[region]) &&
            (ar_addr[source] < region_end_i[region]) &&
            (int'(region_target_i[region]) < NumTargets)) begin
          ar_mapped[source] = 1'b1;
          ar_target[source] = TargetIdxWidth'(region_target_i[region]);
        end
      end
    end
  end

  always_comb begin
    for (int unsigned source = 0; source < NumSources; source++) begin
      budget_available[source] = (source_cfg_i[source][15:8] == 0) || (budget_tokens_q[source] != 0);
      aw_effective_priority[source] = source_priority_i[source];
      ar_effective_priority[source] = source_priority_i[source];
      if (aw_mapped[source])
        aw_effective_priority[source] = effective_priority(source_priority_i[source], aw_age_q[source], aging_cfg_i[aw_target[source]]);
      if (ar_mapped[source])
        ar_effective_priority[source] = effective_priority(source_priority_i[source], ar_age_q[source], aging_cfg_i[ar_target[source]]);
    end
  end

  always_comb begin
    // Unmapped commands retain the xbar's existing decode-error behavior.
    aw_allow = '1;
    ar_allow = '1;
    for (int unsigned source = 0; source < NumSources; source++) begin
      if (aw_valid[source] && aw_mapped[source] && target_qos_enabled(aw_target[source]))
        aw_allow[source] = 1'b0;
      if (ar_valid[source] && ar_mapped[source] && target_qos_enabled(ar_target[source]))
        ar_allow[source] = 1'b0;
    end

    for (int unsigned target = 0; target < NumTargets; target++) begin
      logic selected_valid;
      int unsigned selected;
      int unsigned candidate;
      logic [1:0] best_priority;
      logic lower_priority_waiting;

      // These temporaries are declared inside the target loop.  Give every
      // path an explicit combinational value so a disabled target does not
      // infer latches (and so lint/simulation agree on the QoS bypass path).
      selected_valid = 1'b0;
      selected = 0;
      candidate = 0;
      best_priority = 2'd3;
      lower_priority_waiting = 1'b0;

      // AXI4 keeps AW and W independent.  A later AW must not be held behind
      // an earlier burst's W channel; that can form a backpressure cycle
      // through the xbar's independent write-data routing.
      if (target_qos_enabled(target)) begin
        for (int unsigned source = 0; source < NumSources; source++) begin
          if (aw_valid[source] && aw_mapped[source] && budget_available[source] && (aw_target[source] == target) &&
              (aw_effective_priority[source] != 2'd0)) lower_priority_waiting = 1'b1;
        end
        for (int unsigned offset = 0; offset < NumSources; offset++) begin
          candidate = (rr_aw_q[target] + offset) % NumSources;
          if (aw_valid[candidate] && aw_mapped[candidate] && budget_available[candidate] && (aw_target[candidate] == target) &&
              ((aw_effective_priority[candidate] < best_priority) || !selected_valid) &&
              !((target_cfg_i[target][7:0] != 0) &&
                (p0_grants_q[target] >= target_cfg_i[target][7:0]) && lower_priority_waiting &&
                (aw_effective_priority[candidate] == 2'd0))) begin
            selected = candidate;
            selected_valid = 1'b1;
            best_priority = aw_effective_priority[candidate];
          end
        end
        if (selected_valid) aw_allow[selected] = 1'b1;
      end

      if (target_qos_enabled(target)) begin
        // AW and AR are independent AXI channels.  Do not let the write
        // arbitration result seed the read arbitration decision for the same
        // target when both channels are active in one cycle.
        selected_valid = 1'b0;
        selected = 0;
        best_priority = 2'd3;
        lower_priority_waiting = 1'b0;
        for (int unsigned source = 0; source < NumSources; source++) begin
          if (ar_valid[source] && ar_mapped[source] && budget_available[source] && (ar_target[source] == target) &&
              (ar_effective_priority[source] != 2'd0)) lower_priority_waiting = 1'b1;
        end
        for (int unsigned offset = 0; offset < NumSources; offset++) begin
          candidate = (rr_ar_q[target] + offset) % NumSources;
          if (ar_valid[candidate] && ar_mapped[candidate] && budget_available[candidate] && (ar_target[candidate] == target) &&
              ((ar_effective_priority[candidate] < best_priority) || !selected_valid) &&
              !((target_cfg_i[target][7:0] != 0) &&
                (p0_grants_q[target] >= target_cfg_i[target][7:0]) && lower_priority_waiting &&
                (ar_effective_priority[candidate] == 2'd0))) begin
            selected = candidate;
            selected_valid = 1'b1;
            best_priority = ar_effective_priority[candidate];
          end
        end
        if (selected_valid) ar_allow[selected] = 1'b1;
      end
    end
  end

  for (genvar source = 0; source < NumSources; source++) begin : gen_channels
    always_comb begin
      aw_ready[source] = axi_out[source].aw_ready;
      ar_ready[source] = axi_out[source].ar_ready;
      aw_queue_push[source] = 1'b0;
      aw_queue_pop[source] = 1'b0;
      ar_queue_push[source] = 1'b0;
      ar_queue_pop[source] = 1'b0;
      if (!qos_any_enabled || !EnableCommandHold) begin
        aw_valid[source] = axi_in[source].aw_valid;
        aw_addr[source] = axi_in[source].aw_addr;
        axi_out[source].aw_id = axi_in[source].aw_id; axi_out[source].aw_addr = axi_in[source].aw_addr;
        axi_out[source].aw_len = axi_in[source].aw_len; axi_out[source].aw_size = axi_in[source].aw_size;
        axi_out[source].aw_burst = axi_in[source].aw_burst; axi_out[source].aw_lock = axi_in[source].aw_lock;
        axi_out[source].aw_cache = axi_in[source].aw_cache; axi_out[source].aw_prot = axi_in[source].aw_prot;
        axi_out[source].aw_qos = axi_in[source].aw_qos; axi_out[source].aw_region = axi_in[source].aw_region;
        axi_out[source].aw_atop = axi_in[source].aw_atop; axi_out[source].aw_user = axi_in[source].aw_user;
        axi_out[source].aw_valid = axi_in[source].aw_valid && aw_allow[source];
        axi_in[source].aw_ready = axi_out[source].aw_ready && aw_allow[source];
        ar_valid[source] = axi_in[source].ar_valid;
        ar_addr[source] = axi_in[source].ar_addr;
        axi_out[source].ar_id = axi_in[source].ar_id; axi_out[source].ar_addr = axi_in[source].ar_addr;
        axi_out[source].ar_len = axi_in[source].ar_len; axi_out[source].ar_size = axi_in[source].ar_size;
        axi_out[source].ar_burst = axi_in[source].ar_burst; axi_out[source].ar_lock = axi_in[source].ar_lock;
        axi_out[source].ar_cache = axi_in[source].ar_cache; axi_out[source].ar_prot = axi_in[source].ar_prot;
        axi_out[source].ar_qos = axi_in[source].ar_qos; axi_out[source].ar_region = axi_in[source].ar_region;
        axi_out[source].ar_user = axi_in[source].ar_user;
        axi_out[source].ar_valid = axi_in[source].ar_valid && ar_allow[source];
        axi_in[source].ar_ready = axi_out[source].ar_ready && ar_allow[source];
      end else begin
        aw_valid[source] = (aw_pending_q[source] && (aw_hold_q[source] == 0)) ||
                           (CommandHoldFallThrough && axi_in[source].aw_valid);
        aw_addr[source] = aw_pending_q[source] ? aw_addr_q[source] : axi_in[source].aw_addr;
        axi_out[source].aw_id = aw_pending_q[source] ? aw_id_q[source] : axi_in[source].aw_id;
        axi_out[source].aw_addr = aw_pending_q[source] ? aw_addr_q[source] : axi_in[source].aw_addr;
        axi_out[source].aw_len = aw_pending_q[source] ? aw_len_q[source] : axi_in[source].aw_len;
        axi_out[source].aw_size = aw_pending_q[source] ? aw_size_q[source] : axi_in[source].aw_size;
        axi_out[source].aw_burst = aw_pending_q[source] ? aw_burst_q[source] : axi_in[source].aw_burst;
        axi_out[source].aw_lock = aw_pending_q[source] ? aw_lock_q[source] : axi_in[source].aw_lock;
        axi_out[source].aw_cache = aw_pending_q[source] ? aw_cache_q[source] : axi_in[source].aw_cache;
        axi_out[source].aw_prot = aw_pending_q[source] ? aw_prot_q[source] : axi_in[source].aw_prot;
        axi_out[source].aw_qos = aw_pending_q[source] ? aw_qos_q[source] : axi_in[source].aw_qos;
        axi_out[source].aw_region = aw_pending_q[source] ? aw_region_q[source] : axi_in[source].aw_region;
        axi_out[source].aw_atop = aw_pending_q[source] ? aw_atop_q[source] : axi_in[source].aw_atop;
        axi_out[source].aw_user = aw_pending_q[source] ? aw_user_q[source] : axi_in[source].aw_user;
        axi_out[source].aw_valid = aw_valid[source] && aw_allow[source];
        aw_queue_pop[source] = aw_pending_q[source] && axi_out[source].aw_valid && axi_out[source].aw_ready;
        axi_in[source].aw_ready = !aw_pending_q[source] || aw_queue_pop[source];
        aw_queue_push[source] = axi_in[source].aw_valid && axi_in[source].aw_ready &&
                                (aw_pending_q[source] || !(axi_out[source].aw_valid && axi_out[source].aw_ready));
        ar_valid[source] = (ar_pending_q[source] && (ar_hold_q[source] == 0)) ||
                           (CommandHoldFallThrough && axi_in[source].ar_valid);
        ar_addr[source] = ar_pending_q[source] ? ar_addr_q[source] : axi_in[source].ar_addr;
        axi_out[source].ar_id = ar_pending_q[source] ? ar_id_q[source] : axi_in[source].ar_id;
        axi_out[source].ar_addr = ar_pending_q[source] ? ar_addr_q[source] : axi_in[source].ar_addr;
        axi_out[source].ar_len = ar_pending_q[source] ? ar_len_q[source] : axi_in[source].ar_len;
        axi_out[source].ar_size = ar_pending_q[source] ? ar_size_q[source] : axi_in[source].ar_size;
        axi_out[source].ar_burst = ar_pending_q[source] ? ar_burst_q[source] : axi_in[source].ar_burst;
        axi_out[source].ar_lock = ar_pending_q[source] ? ar_lock_q[source] : axi_in[source].ar_lock;
        axi_out[source].ar_cache = ar_pending_q[source] ? ar_cache_q[source] : axi_in[source].ar_cache;
        axi_out[source].ar_prot = ar_pending_q[source] ? ar_prot_q[source] : axi_in[source].ar_prot;
        axi_out[source].ar_qos = ar_pending_q[source] ? ar_qos_q[source] : axi_in[source].ar_qos;
        axi_out[source].ar_region = ar_pending_q[source] ? ar_region_q[source] : axi_in[source].ar_region;
        axi_out[source].ar_user = ar_pending_q[source] ? ar_user_q[source] : axi_in[source].ar_user;
        axi_out[source].ar_valid = ar_valid[source] && ar_allow[source];
        ar_queue_pop[source] = ar_pending_q[source] && axi_out[source].ar_valid && axi_out[source].ar_ready;
        axi_in[source].ar_ready = !ar_pending_q[source] || ar_queue_pop[source];
        ar_queue_push[source] = axi_in[source].ar_valid && axi_in[source].ar_ready &&
                                (ar_pending_q[source] || !(axi_out[source].ar_valid && axi_out[source].ar_ready));
      end
      w_valid[source] = axi_in[source].w_valid;
      w_ready[source] = axi_in[source].w_ready;
      w_last[source] = axi_in[source].w_last;
      w_data[source] = axi_in[source].w_data;
      w_strb[source] = axi_in[source].w_strb;
      w_user[source] = axi_in[source].w_user;
      // Keep the disabled configuration an exact command-path bypass.  With
      // normal QoS enabled, W has no address and cannot be classified as an
      // enabled or disabled target beat.  A per-source FIFO accepts legal
      // W-before-AW traffic, then releases it only after the ordered AW
      // stream supplies a permit.  This avoids coupling a QoS-off target to
      // another target merely because normal QoS is enabled somewhere else.
      w_buffer_push[source] = 1'b0;
      w_buffer_pop[source] = 1'b0;
      w_buffer_pop_last[source] = 1'b0;
      if (!qos_any_enabled) begin
        axi_out[source].w_data = axi_in[source].w_data;
        axi_out[source].w_strb = axi_in[source].w_strb;
        axi_out[source].w_last = axi_in[source].w_last;
        axi_out[source].w_user = axi_in[source].w_user;
        axi_out[source].w_valid = axi_in[source].w_valid;
        axi_in[source].w_ready = axi_out[source].w_ready;
      end else begin
        axi_out[source].w_data = w_data_q[source][w_rd_ptr_q[source]];
        axi_out[source].w_strb = w_strb_q[source][w_rd_ptr_q[source]];
        axi_out[source].w_last = w_last_q[source][w_rd_ptr_q[source]];
        axi_out[source].w_user = w_user_q[source][w_rd_ptr_q[source]];
        axi_out[source].w_valid = (w_count_q[source] != 0) && (write_permit_q[source] != 0);
        axi_in[source].w_ready = (w_count_q[source] < WBufferDepth) ||
                                 (axi_out[source].w_valid && axi_out[source].w_ready);
        w_buffer_push[source] = axi_in[source].w_valid && axi_in[source].w_ready;
        w_buffer_pop[source] = axi_out[source].w_valid && axi_out[source].w_ready;
        w_buffer_pop_last[source] = w_buffer_pop[source] && axi_out[source].w_last;
      end
      axi_in[source].b_id = axi_out[source].b_id; axi_in[source].b_resp = axi_out[source].b_resp;
      axi_in[source].b_user = axi_out[source].b_user; axi_in[source].b_valid = axi_out[source].b_valid;
      axi_out[source].b_ready = axi_in[source].b_ready;
      axi_in[source].r_id = axi_out[source].r_id; axi_in[source].r_data = axi_out[source].r_data;
      axi_in[source].r_resp = axi_out[source].r_resp; axi_in[source].r_last = axi_out[source].r_last;
      axi_in[source].r_user = axi_out[source].r_user; axi_in[source].r_valid = axi_out[source].r_valid;
      axi_out[source].r_ready = axi_in[source].r_ready;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) begin
        aw_pending_q[source] <= 1'b0;
        ar_pending_q[source] <= 1'b0;
        aw_hold_q[source] <= '0;
        ar_hold_q[source] <= '0;
      end else if (!qos_any_enabled || !EnableCommandHold) begin
        aw_pending_q[source] <= 1'b0;
        ar_pending_q[source] <= 1'b0;
        aw_hold_q[source] <= '0;
        ar_hold_q[source] <= '0;
      end else begin
        case ({aw_queue_push[source], aw_queue_pop[source]})
          2'b10, 2'b11: aw_pending_q[source] <= 1'b1;
          2'b01: aw_pending_q[source] <= 1'b0;
          default: aw_pending_q[source] <= aw_pending_q[source];
        endcase
        case ({ar_queue_push[source], ar_queue_pop[source]})
          2'b10, 2'b11: ar_pending_q[source] <= 1'b1;
          2'b01: ar_pending_q[source] <= 1'b0;
          default: ar_pending_q[source] <= ar_pending_q[source];
        endcase
        if (aw_queue_push[source])
          aw_hold_q[source] <= (HoldNonP0Only && source_priority_i[source] == 0) ? '0 : CommandHoldWidth'(CommandHoldCycles);
        else if (aw_hold_q[source] != 0)
          aw_hold_q[source] <= aw_hold_q[source] - 1'b1;
        if (ar_queue_push[source])
          if (HoldNonP0Only && source_priority_i[source] == 0) begin
            ar_hold_q[source] <= '0;
            // Align a newly arrived P0 command with a held lower-priority
            // command for the same target.  The lower hold counter decrements
            // on this edge, hence the one-cycle subtraction.
            for (int unsigned other = 0; other < NumSources; other++) begin
              if ((other != source) && ar_pending_q[other] &&
                  (source_priority_i[other] != 0) &&
                  (target_for_addr(ar_addr_q[other]) == target_for_addr(axi_in[source].ar_addr)) &&
                  (ar_hold_q[other] != 0))
                ar_hold_q[source] <= ar_hold_q[other] - 1'b1;
            end
          end else
            ar_hold_q[source] <= CommandHoldWidth'(CommandHoldCycles);
        else if (ar_hold_q[source] != 0)
          ar_hold_q[source] <= ar_hold_q[source] - 1'b1;
        if (aw_queue_push[source]) begin
          aw_id_q[source] <= axi_in[source].aw_id; aw_addr_q[source] <= axi_in[source].aw_addr;
          aw_len_q[source] <= axi_in[source].aw_len; aw_size_q[source] <= axi_in[source].aw_size;
          aw_burst_q[source] <= axi_in[source].aw_burst; aw_lock_q[source] <= axi_in[source].aw_lock;
          aw_cache_q[source] <= axi_in[source].aw_cache; aw_prot_q[source] <= axi_in[source].aw_prot;
          aw_qos_q[source] <= axi_in[source].aw_qos; aw_region_q[source] <= axi_in[source].aw_region;
          aw_atop_q[source] <= axi_in[source].aw_atop; aw_user_q[source] <= axi_in[source].aw_user;
        end
        if (ar_queue_push[source]) begin
          ar_id_q[source] <= axi_in[source].ar_id; ar_addr_q[source] <= axi_in[source].ar_addr;
          ar_len_q[source] <= axi_in[source].ar_len; ar_size_q[source] <= axi_in[source].ar_size;
          ar_burst_q[source] <= axi_in[source].ar_burst; ar_lock_q[source] <= axi_in[source].ar_lock;
          ar_cache_q[source] <= axi_in[source].ar_cache; ar_prot_q[source] <= axi_in[source].ar_prot;
          ar_qos_q[source] <= axi_in[source].ar_qos; ar_region_q[source] <= axi_in[source].ar_region;
          ar_user_q[source] <= axi_in[source].ar_user;
        end
      end
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rr_aw_q <= '0;
      rr_ar_q <= '0;
      p0_grants_q <= '0;
      grant_count_o <= '0;
      service_gap_q <= '0;
      max_service_gap_o <= '0;
      aw_age_q <= '0;
      ar_age_q <= '0;
      budget_tokens_q <= '0;
      budget_refill_q <= '0;
      budget_quota_q <= '0;
      write_permit_q <= '0;
      w_rd_ptr_q <= '0;
      w_wr_ptr_q <= '0;
      w_count_q <= '0;
      max_age_o <= '0;
      promotion_count_o <= '0;
      budget_blocked_cycles_o <= '0;
    end else begin
      if (counter_clear_i) begin
        grant_count_o <= '0;
        max_service_gap_o <= '0;
        max_age_o <= '0;
        promotion_count_o <= '0;
        budget_blocked_cycles_o <= '0;
      end
      for (int unsigned source = 0; source < NumSources; source++) begin
        logic source_granted;
        logic [1:0] source_grant_count;
        logic [1:0] promotion_events;
        source_grant_count = (aw_valid[source] && aw_ready[source] && aw_allow[source] && aw_mapped[source]) +
                             (ar_valid[source] && ar_ready[source] && ar_allow[source] && ar_mapped[source]);
        source_granted = source_grant_count != 0;
        promotion_events = '0;
        if (source_cfg_i[source][15:8] != budget_quota_q[source]) begin
          budget_quota_q[source] <= source_cfg_i[source][15:8];
          budget_tokens_q[source] <= source_cfg_i[source][15:8];
          budget_refill_q[source] <= '0;
        end else if (source_cfg_i[source][15:8] == 0) begin
          budget_tokens_q[source] <= '1;
          budget_refill_q[source] <= '0;
        end else if (budget_refill_q[source] >= ((source_cfg_i[source][31:24] == 0) ? 0 : source_cfg_i[source][31:24] - 1'b1)) begin
          if (source_cfg_i[source][15:8] > source_grant_count)
            budget_tokens_q[source] <= source_cfg_i[source][15:8] - source_grant_count;
          else
            budget_tokens_q[source] <= '0;
          budget_refill_q[source] <= '0;
        end else begin
          if (source_granted) begin
            if (budget_tokens_q[source] > source_grant_count)
              budget_tokens_q[source] <= budget_tokens_q[source] - source_grant_count;
            else
              budget_tokens_q[source] <= '0;
          end
          budget_refill_q[source] <= budget_refill_q[source] + 1'b1;
        end
        if (!qos_any_enabled) begin
          write_permit_q[source] <= '0;
          w_rd_ptr_q[source] <= '0;
          w_wr_ptr_q[source] <= '0;
          w_count_q[source] <= '0;
        end else begin
          // All accepted AWs, including a QoS-disabled target, create an
          // ordered W permit while this FIFO mode is active.  AXI4 requires
          // write data for one source to follow its accepted AW order.
          case ({aw_valid[source] && aw_ready[source] && aw_allow[source], w_buffer_pop_last[source]})
            2'b10: if (write_permit_q[source] != '1) write_permit_q[source] <= write_permit_q[source] + 1'b1;
            2'b01: if (write_permit_q[source] != 0) write_permit_q[source] <= write_permit_q[source] - 1'b1;
            default: write_permit_q[source] <= write_permit_q[source];
          endcase
          if (w_buffer_push[source]) begin
            w_data_q[source][w_wr_ptr_q[source]] <= w_data[source];
            w_strb_q[source][w_wr_ptr_q[source]] <= w_strb[source];
            w_last_q[source][w_wr_ptr_q[source]] <= w_last[source];
            w_user_q[source][w_wr_ptr_q[source]] <= w_user[source];
            if (w_wr_ptr_q[source] == WBufferPtrWidth'(WBufferDepth - 1)) w_wr_ptr_q[source] <= '0;
            else w_wr_ptr_q[source] <= w_wr_ptr_q[source] + 1'b1;
          end
          if (w_buffer_pop[source]) begin
            if (w_rd_ptr_q[source] == WBufferPtrWidth'(WBufferDepth - 1)) w_rd_ptr_q[source] <= '0;
            else w_rd_ptr_q[source] <= w_rd_ptr_q[source] + 1'b1;
          end
          case ({w_buffer_push[source], w_buffer_pop[source]})
            2'b10: w_count_q[source] <= w_count_q[source] + 1'b1;
            2'b01: w_count_q[source] <= w_count_q[source] - 1'b1;
            default: w_count_q[source] <= w_count_q[source];
          endcase
        end
        if (((aw_valid[source] && aw_mapped[source] && target_qos_enabled(aw_target[source])) ||
             (ar_valid[source] && ar_mapped[source] && target_qos_enabled(ar_target[source]))) &&
            !budget_available[source] && !counter_clear_i)
          budget_blocked_cycles_o[source] <= telemetry_increment(budget_blocked_cycles_o[source]);

        if (aw_valid[source] && aw_mapped[source] && target_qos_enabled(aw_target[source]) &&
            aw_ready[source] && !aw_allow[source]) begin
          aw_age_q[source] <= aw_age_q[source] + 1'b1;
          if (!counter_clear_i &&
              effective_priority(source_priority_i[source], aw_age_q[source] + 1'b1, aging_cfg_i[aw_target[source]]) <
              effective_priority(source_priority_i[source], aw_age_q[source], aging_cfg_i[aw_target[source]]))
            promotion_events = promotion_events + 1'b1;
        end else if (!aw_valid[source] || (aw_allow[source] && aw_ready[source])) begin
          aw_age_q[source] <= '0;
        end
        if (ar_valid[source] && ar_mapped[source] && target_qos_enabled(ar_target[source]) &&
            ar_ready[source] && !ar_allow[source]) begin
          ar_age_q[source] <= ar_age_q[source] + 1'b1;
          if (!counter_clear_i &&
              effective_priority(source_priority_i[source], ar_age_q[source] + 1'b1, aging_cfg_i[ar_target[source]]) <
              effective_priority(source_priority_i[source], ar_age_q[source], aging_cfg_i[ar_target[source]]))
            promotion_events = promotion_events + 1'b1;
        end else if (!ar_valid[source] || (ar_allow[source] && ar_ready[source])) begin
          ar_age_q[source] <= '0;
        end
        if (!counter_clear_i && (promotion_events != 0))
          promotion_count_o[source] <= telemetry_add(promotion_count_o[source], promotion_events);
      end
      for (int unsigned target = 0; target < NumTargets; target++) begin
        logic granted;
        logic lower_priority_granted;
        logic [1:0] grant_increment;
        logic [1:0] p0_increment;
        logic [15:0] observed_age;
        granted = 1'b0;
        lower_priority_granted = 1'b0;
        grant_increment = '0;
        p0_increment = '0;
        observed_age = max_age_o[target][15:0];
        for (int unsigned source = 0; source < NumSources; source++) begin
          if (aw_valid[source] && aw_mapped[source] && target_qos_enabled(target) &&
              (aw_target[source] == target) && aw_ready[source] && !aw_allow[source] &&
              (aw_age_q[source] + 1'b1 > observed_age))
            observed_age = aw_age_q[source] + 1'b1;
          if (ar_valid[source] && ar_mapped[source] && target_qos_enabled(target) &&
              (ar_target[source] == target) && ar_ready[source] && !ar_allow[source] &&
              (ar_age_q[source] + 1'b1 > observed_age))
            observed_age = ar_age_q[source] + 1'b1;
          if (aw_valid[source] && aw_ready[source] && aw_allow[source] && aw_mapped[source] &&
              (aw_target[source] == target)) begin
            rr_aw_q[target] <= SourceIdxWidth'((source + 1) % NumSources);
            granted = 1'b1;
            grant_increment = grant_increment + 1'b1;
            if (aw_effective_priority[source] == 2'd0) p0_increment = p0_increment + 1'b1;
            else lower_priority_granted = 1'b1;
          end
          if (ar_valid[source] && ar_ready[source] && ar_allow[source] && ar_mapped[source] &&
              (ar_target[source] == target)) begin
            rr_ar_q[target] <= SourceIdxWidth'((source + 1) % NumSources);
            granted = 1'b1;
            grant_increment = grant_increment + 1'b1;
            if (ar_effective_priority[source] == 2'd0) p0_increment = p0_increment + 1'b1;
            else lower_priority_granted = 1'b1;
          end
        end
        if (!counter_clear_i && (grant_increment != 0))
          grant_count_o[target] <= telemetry_add(grant_count_o[target], grant_increment);
        if (!counter_clear_i && (observed_age > max_age_o[target]))
          max_age_o[target] <= observed_age;
        if (granted) begin
          service_gap_q[target] <= '0;
          if (lower_priority_granted) begin
            p0_grants_q[target] <= '0;
          end else if (p0_increment != 0) begin
            if (p0_grants_q[target] <= 8'hff - p0_increment)
              p0_grants_q[target] <= p0_grants_q[target] + p0_increment;
            else
              p0_grants_q[target] <= '1;
          end
        end else if (target_qos_enabled(target)) begin
          service_gap_q[target] <= service_gap_q[target] + 1'b1;
          if (!counter_clear_i && service_gap_q[target] >= max_service_gap_o[target])
            max_service_gap_o[target] <= service_gap_q[target] + 1'b1;
        end
      end
    end
  end
endmodule
