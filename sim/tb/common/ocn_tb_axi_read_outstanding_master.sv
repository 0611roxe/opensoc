module ocn_tb_axi_read_outstanding_master #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 64,
  parameter int unsigned IdWidth = 5,
  parameter logic [AddrWidth-1:0] BaseAddress = '0,
  parameter int unsigned Iterations = 1000,
  parameter int unsigned Window = 8,
  parameter int unsigned BurstLength = 1,
  parameter int unsigned ResponseBackpressurePeriod = 0,
  // Cover the worst supported 32-entry window with 256-cycle target stalls
  // without saturating P99 into the final histogram bin.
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
  output logic [31:0] max_outstanding_o
);
  localparam logic [2:0] TransferSize = $clog2(DataWidth / 8);
  longint unsigned issue_cycle [0:Iterations-1];
  int unsigned latency_histogram [0:LatencyBins-1];

  initial begin
    int unsigned issued, completed, read_beat, read_beats_completed;
    int unsigned outstanding, max_outstanding;
    int unsigned cycles, latency, latency_bin, percentile_count, cumulative;
    longint unsigned latency_sum;
    logic ar_fire, r_fire;

    if (Iterations == 0) $fatal(1, "outstanding master Iterations must be positive");
    if (Window == 0 || Window > (1 << IdWidth))
      $fatal(1, "outstanding master Window exceeds ID capacity");
    if (BurstLength == 0 || BurstLength > 256)
      $fatal(1, "outstanding read master BurstLength must be 1..256");
    if (LatencyBins < 2) $fatal(1, "outstanding master LatencyBins must be at least two");

    done_o = 1'b0;
    error_o = 1'b0;
    average_latency_cycles_o = '0;
    p99_latency_cycles_o = '0;
    max_latency_cycles_o = '0;
    max_outstanding_o = '0;
    axi.aw_id = '0;
    axi.aw_addr = '0;
    axi.aw_len = '0;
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
    axi.w_strb = '0;
    axi.w_last = 1'b0;
    axi.w_user = '0;
    axi.w_valid = 1'b0;
    axi.b_ready = 1'b1;
    axi.ar_id = '0;
    axi.ar_addr = '0;
    axi.ar_len = 8'(BurstLength - 1);
    axi.ar_size = TransferSize;
    axi.ar_burst = axi_pkg::BURST_INCR;
    axi.ar_lock = 1'b0;
    axi.ar_cache = '0;
    axi.ar_prot = '0;
    axi.ar_qos = '0;
    axi.ar_region = '0;
    axi.ar_user = '0;
    axi.ar_valid = 1'b0;
    axi.r_ready = 1'b0;
    for (int unsigned bin = 0; bin < LatencyBins; bin++) latency_histogram[bin] = 0;

    wait (rst_ni === 1'b1);
    repeat (4) @(posedge clk_i);
    issued = 0;
    completed = 0;
    read_beat = 0;
    read_beats_completed = 0;
    outstanding = 0;
    max_outstanding = 0;
    cycles = 0;
    latency_sum = 0;
    ar_fire = 1'b0;
    r_fire = 1'b0;

    while (completed < Iterations) begin
      @(negedge clk_i);
      if (ar_fire) axi.ar_valid = 1'b0;
      if (!axi.ar_valid && issued < Iterations && outstanding < Window) begin
        axi.ar_id = IdWidth'(issued);
        axi.ar_addr = BaseAddress +
                      AddrWidth'((issued % 16) * BurstLength * (DataWidth / 8));
        axi.ar_valid = 1'b1;
      end
      axi.r_ready = (ResponseBackpressurePeriod == 0) ||
                    ((cycles % ResponseBackpressurePeriod) != 0);

      @(posedge clk_i);
      ar_fire = axi.ar_valid && axi.ar_ready;
      r_fire = axi.r_valid && axi.r_ready;
      if (ar_fire) begin
        issue_cycle[issued] = cycles;
        issued++;
        outstanding++;
        if (outstanding > max_outstanding) max_outstanding = outstanding;
      end
      if (r_fire) begin
        if (axi.r_resp != axi_pkg::RESP_OKAY ||
            (axi.r_last != (read_beat == BurstLength - 1)) ||
            axi.r_id != IdWidth'(completed) || axi.r_data != '0) begin
          $error("AXI outstanding read mismatch completed=%0d resp=%0d id=%0d last=%0b data=%h",
                 completed, axi.r_resp, axi.r_id, axi.r_last, axi.r_data);
          error_o = 1'b1;
        end
        read_beats_completed++;
        if (read_beat == BurstLength - 1) begin
          latency = cycles - issue_cycle[completed];
          latency_sum += latency;
          if (latency > max_latency_cycles_o) max_latency_cycles_o = latency;
          latency_bin = (latency < LatencyBins) ? latency : LatencyBins - 1;
          latency_histogram[latency_bin]++;
          completed++;
          read_beat = 0;
          if (outstanding == 0) begin
            $error("AXI outstanding read response underflow");
            error_o = 1'b1;
          end else begin
            outstanding--;
          end
        end else begin
          read_beat++;
        end
      end
      cycles++;
      if (cycles > WatchdogCycles) begin
        $fatal(1, "AXI outstanding read watchdog issued=%0d completed=%0d outstanding=%0d",
               issued, completed, outstanding);
      end
    end

    @(negedge clk_i);
    axi.ar_valid = 1'b0;
    axi.r_ready = 1'b0;
    average_latency_cycles_o = latency_sum / Iterations;
    max_outstanding_o = max_outstanding;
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
    if (read_beats_completed != Iterations * BurstLength) begin
      $error("AXI outstanding read beat accounting mismatch beats=%0d expected=%0d",
             read_beats_completed, Iterations * BurstLength);
      error_o = 1'b1;
    end
    $display("SOCGEN_AXI_OUTSTANDING_READ_METRICS iterations=%0d window=%0d issued=%0d completed=%0d avg_cycles=%0d p99_cycles=%0d max_cycles=%0d max_outstanding=%0d elapsed_cycles=%0d burst_length=%0d r_beats=%0d",
             Iterations, Window, issued, completed, average_latency_cycles_o,
             p99_latency_cycles_o, max_latency_cycles_o, max_outstanding_o, cycles,
             BurstLength, read_beats_completed);
    done_o = 1'b1;
  end
endmodule
