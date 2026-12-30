module ocn_tb_axi_write_protocol_master #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 64,
  parameter int unsigned IdWidth = 5,
  parameter logic [AddrWidth-1:0] GoodAddress = '0,
  parameter logic [AddrWidth-1:0] ErrorAddress = '0,
  parameter logic [AddrWidth-1:0] DeniedAddress = '1,
  parameter int unsigned ResponseHoldCycles = 7,
  parameter int unsigned WatchdogCycles = 1_000_000
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_BUS.Master axi,
  input logic [31:0] target_write_burst_count_i,
  output logic done_o,
  output logic error_o
);
  localparam logic [2:0] TransferSize = $clog2(DataWidth / 8);

  task automatic send_aw(
    input logic [IdWidth-1:0] id,
    input logic [AddrWidth-1:0] address,
    input logic [7:0] length
  );
    begin
      @(negedge clk_i);
      axi.aw_id = id;
      axi.aw_addr = address;
      axi.aw_len = length;
      axi.aw_valid = 1'b1;
      do @(posedge clk_i); while (!axi.aw_ready);
      @(negedge clk_i);
      axi.aw_valid = 1'b0;
    end
  endtask

  task automatic send_w(input logic last, input logic [DataWidth-1:0] data);
    begin
      @(negedge clk_i);
      axi.w_data = data;
      axi.w_last = last;
      axi.w_valid = 1'b1;
      do @(posedge clk_i); while (!axi.w_ready);
      @(negedge clk_i);
      axi.w_valid = 1'b0;
    end
  endtask

  task automatic expect_b(
    input logic [IdWidth-1:0] expected_id,
    input logic [1:0] expected_resp
  );
    logic [IdWidth-1:0] held_id;
    logic [1:0] held_resp;
    begin
      axi.b_ready = 1'b0;
      do @(posedge clk_i); while (!axi.b_valid);
      held_id = axi.b_id;
      held_resp = axi.b_resp;
      if (held_id != expected_id || held_resp != expected_resp)
        $fatal(1, "write protocol B mismatch id=%0d/%0d resp=%0d/%0d",
               held_id, expected_id, held_resp, expected_resp);
      repeat (ResponseHoldCycles) begin
        @(posedge clk_i);
        if (!axi.b_valid || axi.b_id != held_id || axi.b_resp != held_resp)
          $fatal(1, "write protocol B payload changed under backpressure");
      end
      @(negedge clk_i);
      axi.b_ready = 1'b1;
      @(posedge clk_i);
      @(negedge clk_i);
      axi.b_ready = 1'b0;
    end
  endtask

  task automatic expect_target_writes(input logic [31:0] expected);
    begin
      repeat (16) @(posedge clk_i);
      if (target_write_burst_count_i != expected)
        $fatal(1, "write protocol target count mismatch actual=%0d expected=%0d",
               target_write_burst_count_i, expected);
    end
  endtask

  task automatic write_single(
    input logic [IdWidth-1:0] id,
    input logic [AddrWidth-1:0] address,
    input logic [1:0] expected_resp
  );
    begin
      send_aw(id, address, 8'd0);
      send_w(1'b1, DataWidth'(64'h5052_4f54_0000_0000 | id));
      expect_b(id, expected_resp);
    end
  endtask

  initial begin
    done_o = 1'b0;
    error_o = 1'b0;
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
    axi.w_strb = '1;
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
    axi.r_ready = 1'b1;

    wait (rst_ni === 1'b1);
    repeat (4) @(posedge clk_i);

    write_single(IdWidth'(1), GoodAddress, axi_pkg::RESP_OKAY);
    expect_target_writes(1);

    // Early WLAST: declared three beats, terminated on beat zero.
    send_aw(IdWidth'(2), GoodAddress + AddrWidth'(16), 8'd2);
    send_w(1'b1, DataWidth'(64'he001));
    expect_b(IdWidth'(2), axi_pkg::RESP_SLVERR);
    expect_target_writes(1);

    write_single(IdWidth'(3), GoodAddress + AddrWidth'(32), axi_pkg::RESP_OKAY);
    expect_target_writes(2);

    // Missing WLAST: declared two beats, final declared beat has LAST low.
    send_aw(IdWidth'(4), GoodAddress + AddrWidth'(48), 8'd1);
    send_w(1'b0, DataWidth'(64'hd001));
    send_w(1'b0, DataWidth'(64'hd002));
    expect_b(IdWidth'(4), axi_pkg::RESP_SLVERR);
    expect_target_writes(2);

    // A late extra WLAST has no owning AW and must remain blocked locally.
    @(negedge clk_i);
    axi.w_data = DataWidth'(64'h1a7e);
    axi.w_last = 1'b1;
    axi.w_valid = 1'b1;
    repeat (16) begin
      @(posedge clk_i);
      if (axi.w_ready) $fatal(1, "late WLAST unexpectedly entered generated fabric");
    end
    @(negedge clk_i);
    axi.w_valid = 1'b0;

    write_single(IdWidth'(5), GoodAddress + AddrWidth'(64), axi_pkg::RESP_OKAY);
    expect_target_writes(3);

    // Decode error is generated before the target and must not create a target request.
    write_single(IdWidth'(6), DeniedAddress, axi_pkg::RESP_DECERR);
    expect_target_writes(3);
    write_single(IdWidth'(7), GoodAddress + AddrWidth'(80), axi_pkg::RESP_OKAY);
    expect_target_writes(4);

    // A legal target error must propagate through the generated chain unchanged.
    write_single(IdWidth'(8), ErrorAddress, axi_pkg::RESP_SLVERR);
    expect_target_writes(5);
    write_single(IdWidth'(9), GoodAddress + AddrWidth'(96), axi_pkg::RESP_OKAY);
    expect_target_writes(6);

    $display("SOCGEN_AXI_WRITE_PROTOCOL_MASTER_PASS early=1 missing=1 late_blocked=1 slverr=1 decerr=1 clean=4 target_writes=%0d",
             target_write_burst_count_i);
    done_o = 1'b1;
  end

  initial begin
    wait (rst_ni === 1'b1);
    repeat (WatchdogCycles) @(posedge clk_i);
    if (!done_o) $fatal(1, "write protocol master watchdog expired");
  end
endmodule
