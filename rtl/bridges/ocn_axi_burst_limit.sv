`include "axi/typedef.svh"
`include "axi/assign.svh"

// Limit supported AXI INCR bursts to MaxLen while preserving the upstream
// transaction boundary.  This is used before the 64-to-32 downsizer: 128
// 64-bit beats become at most 256 32-bit beats, within AXI4's AxLEN range.
module ocn_axi_burst_limit #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 64,
  parameter int unsigned IdWidth = 7,
  parameter int unsigned UserWidth = 1,
  parameter int unsigned MaxReadTxns = 4,
  parameter int unsigned MaxWriteTxns = 4,
  parameter logic [7:0] MaxLen = 8'd127,
  // Insert a registered cut through the PULP burst splitter when this
  // adapter is placed behind a combinational xbar.  The default preserves
  // the legacy latency; generated multi-clock compositions enable it to
  // prevent a zero-delay ready/response feedback loop in fast simulators.
  parameter bit CutPath = 1'b0,
  // Cut the boundary between the imported splitter and OCN's response repair
  // monitor. Generated chains enable this to break READY feedback there.
  parameter bit CutMonitorPath = 1'b0,
  // The normal OCN platform places a width converter immediately downstream.
  // That converter consumes malformed late/extra R beats while idle, so this
  // monitor must not wait for a beat which is intentionally hidden there.
  // Standalone users keep the conservative local drain (default 0).
  parameter bit DownstreamConsumesLateR = 1'b0
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Slave axi_in,
  AXI_BUS.Master axi_out
);
  typedef logic [AddrWidth-1:0] addr_t;
  typedef logic [DataWidth-1:0] data_t;
  typedef logic [DataWidth/8-1:0] strb_t;
  typedef logic [IdWidth-1:0] id_t;
  typedef logic [UserWidth-1:0] user_t;
  `AXI_TYPEDEF_AW_CHAN_T(aw_chan_t, addr_t, id_t, user_t)
  `AXI_TYPEDEF_W_CHAN_T(w_chan_t, data_t, strb_t, user_t)
  `AXI_TYPEDEF_B_CHAN_T(b_chan_t, id_t, user_t)
  `AXI_TYPEDEF_AR_CHAN_T(ar_chan_t, addr_t, id_t, user_t)
  `AXI_TYPEDEF_R_CHAN_T(r_chan_t, data_t, id_t, user_t)
  `AXI_TYPEDEF_REQ_T(req_t, aw_chan_t, w_chan_t, ar_chan_t)
  `AXI_TYPEDEF_RESP_T(resp_t, b_chan_t, r_chan_t)
  req_t in_req, splitter_raw_req, splitter_req, target_req, target_cut_req;
  resp_t in_resp, splitter_raw_resp, splitter_resp, target_resp, target_cut_resp, pulp_in_resp;

  // The upstream PULP splitter assumes a well-formed downstream R channel.
  // Keep that implementation for the normal path, but make malformed target
  // responses fail closed: an early/missing RLAST is completed with synthetic
  // SLVERR beats, while late/extra beats are consumed without reaching the
  // source.  Without this monitor an early RLAST leaves the splitter waiting
  // forever for a beat that the target has already retired.
  localparam int unsigned IdCount = 1 << IdWidth;
  logic [IdCount-1:0] target_read_active_by_id_q;
  logic [8:0] target_read_expected_by_id_q [IdCount];
  logic [8:0] target_read_count_by_id_q [IdCount];
  logic [8:0] synthetic_r_remaining_q, drain_r_remaining_q;
  logic [IdWidth-1:0] synthetic_r_id_q;
  logic [IdCount-1:0] late_r_pending_by_id_q;
  logic normalized_target_r_last;
  logic response_id_active;
  logic downstream_ar_fire, downstream_r_fire, same_cycle_ar_r;
  logic [8:0] response_expected, response_count;
  assign response_id_active = target_read_active_by_id_q[target_resp.r.id];
  assign downstream_ar_fire = target_req.ar_valid && target_resp.ar_ready;
  assign downstream_r_fire = target_resp.r_valid && target_req.r_ready;
  assign same_cycle_ar_r = downstream_ar_fire && downstream_r_fire &&
                           (target_req.ar.id == target_resp.r.id) &&
                           !response_id_active &&
                           !late_r_pending_by_id_q[target_resp.r.id];
  assign response_expected = same_cycle_ar_r ?
    ({1'b0, target_req.ar.len} + 1'b1) :
    target_read_expected_by_id_q[target_resp.r.id];
  assign response_count = same_cycle_ar_r ? '0 :
    target_read_count_by_id_q[target_resp.r.id];

  always_comb begin
    target_req = splitter_req;
    splitter_resp = target_resp;
    normalized_target_r_last = target_resp.r.last;
    if ((response_id_active || same_cycle_ar_r) && target_resp.r_valid) begin
      if ((response_count + 1'b1) < response_expected &&
          target_resp.r.last)
        normalized_target_r_last = 1'b0;
      else if ((response_count + 1'b1) >= response_expected &&
               !target_resp.r.last) begin
        normalized_target_r_last = 1'b1;
        splitter_resp.r.resp = axi_pkg::RESP_SLVERR;
      end
    end
    if (synthetic_r_remaining_q != 0) begin
      target_req.ar_valid = 1'b0;
      splitter_resp.ar_ready = 1'b0;
      target_req.r_ready = 1'b0;
      splitter_resp.r_valid = 1'b1;
      splitter_resp.r.id = synthetic_r_id_q;
      splitter_resp.r.data = '0;
      splitter_resp.r.resp = axi_pkg::RESP_SLVERR;
      splitter_resp.r.last = (synthetic_r_remaining_q == 1);
    end else if (drain_r_remaining_q != 0) begin
      target_req.ar_valid = 1'b0;
      splitter_resp.ar_ready = 1'b0;
      target_req.r_ready = 1'b1;
      splitter_resp.r_valid = 1'b0;
    end else if (late_r_pending_by_id_q[target_resp.r.id]) begin
      target_req.ar_valid = 1'b0;
      splitter_resp.ar_ready = 1'b0;
      target_req.r_ready = 1'b1;
      splitter_resp.r_valid = 1'b0;
    end else if ((response_id_active || same_cycle_ar_r) && target_resp.r_valid) begin
      splitter_resp.r.last = normalized_target_r_last;
    end else if (!DownstreamConsumesLateR && !response_id_active &&
                 target_resp.r_valid &&
                 !(target_req.ar_valid && target_resp.ar_ready)) begin
      target_req.r_ready = 1'b1;
      splitter_resp.r_valid = 1'b0;
    end
    if (splitter_req.ar_valid &&
        target_read_active_by_id_q[splitter_req.ar.id]) begin
      // The repair monitor has one response counter per ID. AXI requires
      // same-ID responses to remain ordered, so serialize repeated IDs here
      // while preserving concurrency between distinct IDs.
      target_req.ar_valid = 1'b0;
      splitter_resp.ar_ready = 1'b0;
    end
  end

  // axi_burst_splitter_gran records only an error bit for an earlier write
  // segment and otherwise returns SLVERR on the final B.  Preserve the first
  // concrete non-OKAY response per AXI ID so OCN's aggregation policy is
  // deterministic: the original burst receives its first failing response.
  logic [IdCount-1:0] first_b_error_valid_q;
  logic [1:0] first_b_error_resp_q [IdCount];
  logic intermediate_b_fire, final_b_fire;

  `AXI_ASSIGN_TO_REQ(in_req, axi_in)
  `AXI_ASSIGN_FROM_RESP(axi_in, in_resp)

  assign intermediate_b_fire = target_resp.b_valid && splitter_req.b_ready &&
                               !pulp_in_resp.b_valid;
  assign final_b_fire = pulp_in_resp.b_valid && in_req.b_ready;

  always_comb begin
    in_resp = pulp_in_resp;
    if (pulp_in_resp.b_valid) begin
      if (first_b_error_valid_q[pulp_in_resp.b.id])
        in_resp.b.resp = axi_pkg::resp_t'(first_b_error_resp_q[pulp_in_resp.b.id]);
      else if (target_resp.b_valid && target_resp.b.id == pulp_in_resp.b.id &&
               target_resp.b.resp != axi_pkg::RESP_OKAY)
        in_resp.b.resp = target_resp.b.resp;
    end
  end

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      first_b_error_valid_q <= '0;
      for (int unsigned id = 0; id < IdCount; id++)
        first_b_error_resp_q[id] <= axi_pkg::RESP_OKAY;
      target_read_active_by_id_q <= '0;
      late_r_pending_by_id_q <= '0;
      for (int unsigned id = 0; id < IdCount; id++) begin
        target_read_expected_by_id_q[id] <= '0;
        target_read_count_by_id_q[id] <= '0;
      end
      synthetic_r_remaining_q <= '0;
      drain_r_remaining_q <= '0;
      synthetic_r_id_q <= '0;
    end else begin
      // A missing-RLAST repair may be followed by one late response beat.
      // Keep the guard for one cycle so that beat cannot be mistaken for a
      // same-cycle response to a newly accepted AR, then allow the ID to be
      // reused even when no late beat arrives.
      late_r_pending_by_id_q <= '0;
      if (intermediate_b_fire && target_resp.b.resp != axi_pkg::RESP_OKAY &&
          !first_b_error_valid_q[target_resp.b.id]) begin
        first_b_error_valid_q[target_resp.b.id] <= 1'b1;
        first_b_error_resp_q[target_resp.b.id] <= target_resp.b.resp;
      end
      if (final_b_fire) begin
        first_b_error_valid_q[pulp_in_resp.b.id] <= 1'b0;
      end

      // Capture each downstream AR segment.  The PULP splitter emits at most
      // MaxLen+1 beats per segment, so a nine-bit count covers a legal 256
      // beat upstream burst after fragmentation.
      if (downstream_ar_fire && !downstream_r_fire) begin
        target_read_active_by_id_q[target_req.ar.id] <= 1'b1;
        target_read_expected_by_id_q[target_req.ar.id] <=
          {1'b0, target_req.ar.len} + 1'b1;
        target_read_count_by_id_q[target_req.ar.id] <= '0;
        synthetic_r_remaining_q <= '0;
        drain_r_remaining_q <= '0;
        synthetic_r_id_q <= target_req.ar.id;
      end

      // A synthetic response is consumed by the splitter, not by the target.
      if (synthetic_r_remaining_q != 0 && splitter_req.r_ready) begin
        if (synthetic_r_remaining_q == 1) begin
          synthetic_r_remaining_q <= '0;
          target_read_active_by_id_q[synthetic_r_id_q] <= 1'b0;
          target_read_count_by_id_q[synthetic_r_id_q] <= '0;
          late_r_pending_by_id_q[synthetic_r_id_q] <= 1'b1;
        end else begin
          synthetic_r_remaining_q <= synthetic_r_remaining_q - 1'b1;
        end
      end

      // Consume target-side responses on the real path or in the drain path.
      if (downstream_r_fire) begin
        if (late_r_pending_by_id_q[target_resp.r.id]) begin
          late_r_pending_by_id_q[target_resp.r.id] <= 1'b0;
        end else if (drain_r_remaining_q != 0) begin
          if (drain_r_remaining_q == 1)
            drain_r_remaining_q <= '0;
          else
            drain_r_remaining_q <= drain_r_remaining_q - 1'b1;
        end else if (splitter_req.r_ready && (response_id_active || same_cycle_ar_r)) begin
          if ((response_count + 1'b1) < response_expected) begin
            target_read_active_by_id_q[target_resp.r.id] <= 1'b1;
            target_read_expected_by_id_q[target_resp.r.id] <= response_expected;
            target_read_count_by_id_q[target_resp.r.id] <= response_count + 1'b1;
          end
          if (target_resp.r.last) begin
            if ((response_count + 1'b1) < response_expected) begin
              // Early RLAST: fill the remainder of this downstream segment
              // with error beats.  RLAST means the target retired its burst;
              // do not wait speculatively for additional target beats.
              synthetic_r_remaining_q <=
                response_expected - (response_count + 1'b1);
              synthetic_r_id_q <= target_resp.r.id;
            end else begin
              target_read_active_by_id_q[target_resp.r.id] <= 1'b0;
              target_read_count_by_id_q[target_resp.r.id] <= '0;
              // Keep one cycle of protection for an extra late beat after a
              // target has already terminated the segment.
              if (!downstream_ar_fire)
                late_r_pending_by_id_q[target_resp.r.id] <= 1'b1;
            end
          end else if ((response_count + 1'b1) >= response_expected) begin
            // Missing RLAST at the declared boundary was normalized
            // combinationally on this real beat.  A late responder beat, if
            // one appears, is consumed by the idle-path guard above.
            target_read_active_by_id_q[target_resp.r.id] <= 1'b0;
            target_read_count_by_id_q[target_resp.r.id] <= '0;
            if (!downstream_ar_fire)
              late_r_pending_by_id_q[target_resp.r.id] <= 1'b1;
          end
        end
      end
    end
  end

  axi_burst_splitter_gran #(
    .MaxReadTxns(MaxReadTxns), .MaxWriteTxns(MaxWriteTxns), .CutPath(CutPath),
    // OCN owns legality checks in the following width/slow-target adapters.
    // Do not reject normal cache=0 single-beat traffic before length limiting.
    .DisableChecks(1'b1), .FullBW(1'b0), .AddrWidth(AddrWidth),
    .DataWidth(DataWidth), .IdWidth(IdWidth), .UserWidth(UserWidth),
    .axi_req_t(req_t), .axi_resp_t(resp_t), .axi_aw_chan_t(aw_chan_t),
    .axi_w_chan_t(w_chan_t), .axi_b_chan_t(b_chan_t), .axi_ar_chan_t(ar_chan_t),
    .axi_r_chan_t(r_chan_t)
  ) i_splitter (
    .clk_i, .rst_ni, .len_limit_i(MaxLen), .slv_req_i(in_req),
    .slv_resp_o(pulp_in_resp), .mst_req_o(splitter_raw_req), .mst_resp_i(splitter_raw_resp)
  );

  axi_multicut #(
    .NoCuts(CutMonitorPath), .aw_chan_t(aw_chan_t), .w_chan_t(w_chan_t),
    .b_chan_t(b_chan_t), .ar_chan_t(ar_chan_t), .r_chan_t(r_chan_t),
    .axi_req_t(req_t), .axi_resp_t(resp_t)
  ) i_monitor_cut (
    .clk_i, .rst_ni, .slv_req_i(splitter_raw_req), .slv_resp_o(splitter_raw_resp),
    .mst_req_o(splitter_req), .mst_resp_i(splitter_resp)
  );

  // Slow protocol bridges can feed READY combinationally back into the repair
  // monitor. Use the same generated cut policy at this ownership boundary.
  axi_multicut #(
    .NoCuts(CutMonitorPath), .aw_chan_t(aw_chan_t), .w_chan_t(w_chan_t),
    .b_chan_t(b_chan_t), .ar_chan_t(ar_chan_t), .r_chan_t(r_chan_t),
    .axi_req_t(req_t), .axi_resp_t(resp_t)
  ) i_target_cut (
    .clk_i, .rst_ni, .slv_req_i(target_req), .slv_resp_o(target_resp),
    .mst_req_o(target_cut_req), .mst_resp_i(target_cut_resp)
  );

  `AXI_ASSIGN_FROM_REQ(axi_out, target_cut_req)
  `AXI_ASSIGN_TO_RESP(target_cut_resp, axi_out)
endmodule
