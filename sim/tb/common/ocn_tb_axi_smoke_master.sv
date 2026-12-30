module ocn_tb_axi_smoke_master #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 64,
  parameter int unsigned IdWidth = 5,
  parameter logic [AddrWidth-1:0] AllowedAddr = '0,
  parameter logic [AddrWidth-1:0] DeniedAddr = '0,
  parameter bit TestDenied = 1'b0,
  parameter logic [DataWidth-1:0] DataValue = '0,
  parameter int unsigned Iterations = 1,
  parameter int unsigned Phases = 1,
  parameter bit AbortOnReset = 1'b0,
  parameter int unsigned WatchdogCycles = 10000
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Master axi,
  output logic done_o,
  output logic error_o
);
  localparam logic [2:0] TransferSize = $clog2(DataWidth / 8);
  logic reset_abort;

  task automatic write_single(input logic [AddrWidth-1:0] address,
                              input logic [DataWidth-1:0] data,
                              input logic [1:0] expected_response);
    bit aw_pending;
    bit w_pending;
    bit aw_handshake;
    bit w_handshake;
    int unsigned cycles;
    begin
      @(negedge clk_i);
      axi.aw_id = IdWidth'(1);
      axi.aw_addr = address;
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
      axi.aw_valid = 1'b1;
      axi.w_data = data;
      axi.w_strb = '1;
      axi.w_last = 1'b1;
      axi.w_user = '0;
      axi.w_valid = 1'b1;
      aw_pending = 1'b1;
      w_pending = 1'b1;
      cycles = 0;
      while (aw_pending || w_pending) begin
        @(posedge clk_i);
        if (AbortOnReset && rst_ni !== 1'b1) begin
          axi.aw_valid = 1'b0;
          axi.w_valid = 1'b0;
          reset_abort = 1'b1;
          return;
        end
        aw_handshake = aw_pending && axi.aw_ready;
        w_handshake = w_pending && axi.w_ready;
        @(negedge clk_i);
        if (aw_handshake) begin
          axi.aw_valid = 1'b0;
          aw_pending = 1'b0;
        end
        if (w_handshake) begin
          axi.w_valid = 1'b0;
          w_pending = 1'b0;
        end
        cycles++;
        if (cycles > WatchdogCycles) begin
          $error("AXI smoke master write request timeout address=%h aw_pending=%0b w_pending=%0b aw=%0b/%0b w=%0b/%0b",
                 address, aw_pending, w_pending, axi.aw_valid, axi.aw_ready, axi.w_valid, axi.w_ready);
          error_o = 1'b1;
          return;
        end
      end
      axi.b_ready = 1'b1;
      cycles = 0;
      do begin
        @(posedge clk_i);
        if (AbortOnReset && rst_ni !== 1'b1) begin
          axi.b_ready = 1'b0;
          reset_abort = 1'b1;
          return;
        end
        cycles++;
        if (cycles > WatchdogCycles) begin
          $error("AXI smoke master B timeout address=%h", address);
          error_o = 1'b1;
          axi.b_ready = 1'b0;
          return;
        end
      end while (!axi.b_valid);
      if (axi.b_resp != expected_response || axi.b_id != IdWidth'(1)) begin
        $error("AXI smoke master B mismatch address=%h response=%0d id=%0d", address, axi.b_resp, axi.b_id);
        error_o = 1'b1;
      end
      @(negedge clk_i);
      axi.b_ready = 1'b0;
    end
  endtask

  task automatic read_single(input logic [AddrWidth-1:0] address,
                             input logic [1:0] expected_response,
                             input logic [DataWidth-1:0] expected_data,
                             input bit check_data);
    int unsigned cycles;
    begin
      @(negedge clk_i);
      axi.ar_id = IdWidth'(2);
      axi.ar_addr = address;
      axi.ar_len = '0;
      axi.ar_size = TransferSize;
      axi.ar_burst = axi_pkg::BURST_INCR;
      axi.ar_lock = 1'b0;
      axi.ar_cache = '0;
      axi.ar_prot = '0;
      axi.ar_qos = '0;
      axi.ar_region = '0;
      axi.ar_user = '0;
      axi.ar_valid = 1'b1;
      cycles = 0;
      do begin
        @(posedge clk_i);
        if (AbortOnReset && rst_ni !== 1'b1) begin
          axi.ar_valid = 1'b0;
          reset_abort = 1'b1;
          return;
        end
        cycles++;
        if (cycles > WatchdogCycles) begin
          $error("AXI smoke master AR timeout address=%h", address);
          error_o = 1'b1;
          axi.ar_valid = 1'b0;
          return;
        end
      end while (!axi.ar_ready);
      @(negedge clk_i);
      axi.ar_valid = 1'b0;
      axi.r_ready = 1'b1;
      cycles = 0;
      do begin
        @(posedge clk_i);
        if (AbortOnReset && rst_ni !== 1'b1) begin
          axi.r_ready = 1'b0;
          reset_abort = 1'b1;
          return;
        end
        cycles++;
        if (cycles > WatchdogCycles) begin
          $error("AXI smoke master R timeout address=%h", address);
          error_o = 1'b1;
          axi.r_ready = 1'b0;
          return;
        end
      end while (!axi.r_valid);
      if (axi.r_resp != expected_response || axi.r_id != IdWidth'(2) || !axi.r_last ||
          (check_data && axi.r_data != expected_data)) begin
        $error("AXI smoke master R mismatch address=%h response=%0d id=%0d last=%0b data=%h expected=%h",
               address, axi.r_resp, axi.r_id, axi.r_last, axi.r_data, expected_data);
        error_o = 1'b1;
      end
      @(negedge clk_i);
      axi.r_ready = 1'b0;
    end
  endtask

  initial begin
    time start_time;
    if (Iterations == 0) $fatal(1, "AXI smoke master Iterations must be positive");
    if (Phases == 0) $fatal(1, "AXI smoke master Phases must be positive");
    done_o = 1'b0;
    error_o = 1'b0;
    reset_abort = 1'b0;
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
    axi.r_ready = 1'b0;
    for (int unsigned phase = 0; phase < Phases; phase++) begin
      if (phase != 0) begin
        wait (rst_ni === 1'b0);
        done_o = 1'b0;
        error_o = 1'b0;
      end
      wait (rst_ni === 1'b1);
      reset_abort = 1'b0;
      repeat (4) @(posedge clk_i);
      start_time = $time;
      for (int unsigned iteration = 0; iteration < Iterations; iteration++) begin
        write_single(AllowedAddr, DataValue, axi_pkg::RESP_OKAY);
        if (reset_abort) break;
        read_single(AllowedAddr, axi_pkg::RESP_OKAY, DataValue, 1'b1);
        if (reset_abort) break;
        if (TestDenied && iteration == 0) begin
          read_single(DeniedAddr, axi_pkg::RESP_DECERR, '0, 1'b0);
          if (reset_abort) break;
          read_single(AllowedAddr, axi_pkg::RESP_OKAY, DataValue, 1'b1);
          if (reset_abort) break;
        end
      end
      $display("SOCGEN_AXI_SMOKE_MASTER_METRICS phase=%0d iterations=%0d elapsed=%0t",
               phase, Iterations, $time - start_time);
      done_o = 1'b1;
    end
  end
endmodule
