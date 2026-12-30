module ocn_tb_axi_write_outstanding_master #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 64,
  parameter int unsigned IdWidth = 5,
  parameter logic [AddrWidth-1:0] BaseAddress = '0,
  parameter int unsigned Iterations = 1000,
  parameter int unsigned Window = 8,
  parameter int unsigned BurstLength = 1,
  parameter int unsigned AwWGapCycles = 0,
  parameter int unsigned ResponseBackpressurePeriod = 0,
  parameter int unsigned ResponseBackpressureCycles = 0,
  parameter int unsigned LatencyBins = 65536,
  parameter int unsigned WatchdogCycles = 10_000_000
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Master axi,
  output logic done_o,
  output logic error_o,
  output logic [63:0] average_latency_cycles_o,
  output logic [31:0] p99_latency_cycles_o,
  output logic [31:0] max_latency_cycles_o,
  output logic [31:0] max_outstanding_o,
  output logic [31:0] max_aw_ahead_o
);
  localparam logic [2:0] TransferSize = $clog2(DataWidth / 8);
  longint unsigned issue_cycle [0:Iterations-1];
  int unsigned latency_histogram [0:LatencyBins-1];

  initial begin
    int unsigned issued, w_sent, w_beat, w_beats_sent;
    int unsigned completed, outstanding, max_outstanding, max_aw_ahead;
    int unsigned cycles, latency, latency_bin, percentile_count, cumulative, b_hold_remaining;
    int unsigned b_stall_run, max_b_stall_observed;
    int unsigned observed_aw_w_gap, min_aw_w_gap, max_aw_w_gap;
    longint unsigned latency_sum;
    logic aw_fire, w_fire, b_fire;

    if (Iterations == 0) $fatal(1, "outstanding write master Iterations must be positive");
    if (Window == 0 || Window > (1 << IdWidth))
      $fatal(1, "outstanding write master Window exceeds ID capacity");
    if (BurstLength == 0 || BurstLength > 256)
      $fatal(1, "outstanding write master BurstLength must be 1..256");
    if (LatencyBins < 2) $fatal(1, "outstanding write master LatencyBins must be at least two");

    done_o = 1'b0;
    error_o = 1'b0;
    average_latency_cycles_o = '0;
    p99_latency_cycles_o = '0;
    max_latency_cycles_o = '0;
    max_outstanding_o = '0;
    max_aw_ahead_o = '0;
    axi.aw_id = '0;
    axi.aw_addr = '0;
    axi.aw_len = 8'(BurstLength - 1);
    axi.aw_size = TransferSize;
    axi.aw_burst = axi_pkg::BURST_INCR;
    axi.aw_lock = 1'b0;
    axi.aw_cache = '0;
    axi.aw_prot = '0;
    axi.aw_qos = '0;
    axi.aw_region = '0;
    axi.aw_atop = '0;
    axi.aw_user = '0;
    axi.aw_valid = 1'b0;
    axi.w_data = '0;
    axi.w_strb = '1;
    axi.w_last = 1'b1;
    axi.w_user = '0;
    axi.w_valid = 1'b0;
    axi.b_ready = 1'b0;
    axi.ar_id = '0;
    axi.ar_addr = '0;
    axi.ar_len = '0;
    axi.ar_size = TransferSize;
    axi.ar_burst = axi_pkg::BURST_INCR;
    axi.ar_lock = 1'b0;
    axi.ar_cache = '0;
    axi.ar_prot = '0;
    axi.ar_qos = '0;
    axi.ar_region = '0;
    axi.ar_user = '0;
    axi.ar_valid = 1'b0;
    axi.r_ready = 1'b1;
    for (int unsigned bin = 0; bin < LatencyBins; bin++) latency_histogram[bin] = 0;

    wait (rst_ni === 1'b1);
    repeat (4) @(posedge clk_i);
    issued = 0;
    w_sent = 0;
    w_beat = 0;
    w_beats_sent = 0;
    completed = 0;
    outstanding = 0;
    max_outstanding = 0;
    max_aw_ahead = 0;
    cycles = 0;
    latency_sum = 0;
    aw_fire = 1'b0;
    w_fire = 1'b0;
    b_fire = 1'b0;
    b_hold_remaining = ResponseBackpressureCycles;
    b_stall_run = 0;
    max_b_stall_observed = 0;
    min_aw_w_gap = 32'hffff_ffff;
    max_aw_w_gap = 0;

    while (completed < Iterations) begin
      @(negedge clk_i);
      if (aw_fire) axi.aw_valid = 1'b0;
      if (w_fire) axi.w_valid = 1'b0;
      if (!axi.aw_valid && issued < Iterations && outstanding < Window) begin
        axi.aw_id = IdWidth'(issued);
        // Keep every legal power-of-two boundary burst naturally aligned and
        // below the next 4 KiB boundary while still rotating the address.
        axi.aw_addr = BaseAddress +
                      AddrWidth'((issued % 16) * BurstLength * (DataWidth / 8));
        axi.aw_valid = 1'b1;
      end
      if (!axi.w_valid && w_sent < issued &&
          cycles >= issue_cycle[w_sent] + AwWGapCycles) begin
        axi.w_data = DataWidth'(64'h5752_0000_0000_0000 |
                                (64'(w_sent) << 8) | 64'(w_beat));
        axi.w_last = (w_beat == BurstLength - 1);
        axi.w_valid = 1'b1;
      end
      if (ResponseBackpressureCycles != 0) begin
        if (axi.b_valid && b_hold_remaining != 0) begin
          axi.b_ready = 1'b0;
          b_hold_remaining--;
        end else begin
          axi.b_ready = 1'b1;
        end
      end else begin
        axi.b_ready = (ResponseBackpressurePeriod == 0) ||
                      ((cycles % ResponseBackpressurePeriod) != 0);
      end

      @(posedge clk_i);
      aw_fire = axi.aw_valid && axi.aw_ready;
      w_fire = axi.w_valid && axi.w_ready;
      b_fire = axi.b_valid && axi.b_ready;
      if (axi.b_valid && !axi.b_ready) begin
        b_stall_run++;
        if (b_stall_run > max_b_stall_observed) max_b_stall_observed = b_stall_run;
      end else begin
        b_stall_run = 0;
      end
      if (aw_fire) begin
        issue_cycle[issued] = cycles;
        issued++;
        outstanding++;
        if (outstanding > max_outstanding) max_outstanding = outstanding;
      end
      if (w_fire) begin
        if (w_beat == 0) begin
          observed_aw_w_gap = cycles - issue_cycle[w_sent];
          if (observed_aw_w_gap < min_aw_w_gap) min_aw_w_gap = observed_aw_w_gap;
          if (observed_aw_w_gap > max_aw_w_gap) max_aw_w_gap = observed_aw_w_gap;
        end
        w_beats_sent++;
        if (w_beat == BurstLength - 1) begin
          w_beat = 0;
          w_sent++;
        end else begin
          w_beat++;
        end
      end
      if ((issued - w_sent) > max_aw_ahead) max_aw_ahead = issued - w_sent;
      if (b_fire) begin
        b_hold_remaining = ResponseBackpressureCycles;
        if (axi.b_resp != axi_pkg::RESP_OKAY || axi.b_id != IdWidth'(completed)) begin
          $error("AXI outstanding write mismatch completed=%0d resp=%0d id=%0d",
                 completed, axi.b_resp, axi.b_id);
          error_o = 1'b1;
        end
        latency = cycles - issue_cycle[completed];
        latency_sum += latency;
        if (latency > max_latency_cycles_o) max_latency_cycles_o = latency;
        latency_bin = (latency < LatencyBins) ? latency : LatencyBins - 1;
        latency_histogram[latency_bin]++;
        completed++;
        if (outstanding == 0) begin
          $error("AXI outstanding write response underflow");
          error_o = 1'b1;
        end else begin
          outstanding--;
        end
      end
      cycles++;
      if (cycles > WatchdogCycles)
        $fatal(1, "AXI outstanding write watchdog aw=%0d w=%0d b=%0d outstanding=%0d",
               issued, w_sent, completed, outstanding);
    end

    @(negedge clk_i);
    axi.aw_valid = 1'b0;
    axi.w_valid = 1'b0;
    axi.b_ready = 1'b0;
    if (issued != Iterations || w_sent != Iterations ||
        w_beats_sent != Iterations * BurstLength || outstanding != 0) begin
      $error("AXI outstanding write accounting mismatch aw=%0d w=%0d beats=%0d b=%0d outstanding=%0d",
             issued, w_sent, w_beats_sent, completed, outstanding);
      error_o = 1'b1;
    end
    average_latency_cycles_o = latency_sum / Iterations;
    max_outstanding_o = max_outstanding;
    max_aw_ahead_o = max_aw_ahead;
    percentile_count = (Iterations * 99 + 99) / 100;
    cumulative = 0;
    p99_latency_cycles_o = LatencyBins - 1;
    for (int unsigned bin = 0; bin < LatencyBins; bin++) begin
      cumulative += latency_histogram[bin];
      if (cumulative >= percentile_count) begin
        p99_latency_cycles_o = bin;
        break;
      end
    end
    $display("SOCGEN_AXI_OUTSTANDING_WRITE_METRICS iterations=%0d window=%0d aw_w_gap=%0d b_backpressure=%0d aw_issued=%0d w_sent=%0d completed=%0d avg_cycles=%0d p99_cycles=%0d max_cycles=%0d max_outstanding=%0d max_aw_ahead=%0d min_aw_w_gap=%0d max_aw_w_gap=%0d max_b_stall=%0d elapsed_cycles=%0d burst_length=%0d w_beats=%0d",
             Iterations, Window, AwWGapCycles, ResponseBackpressureCycles,
             issued, w_sent, completed,
             average_latency_cycles_o, p99_latency_cycles_o, max_latency_cycles_o,
             max_outstanding_o, max_aw_ahead_o, min_aw_w_gap, max_aw_w_gap,
             max_b_stall_observed, cycles, BurstLength, w_beats_sent);
    done_o = 1'b1;
  end
endmodule
