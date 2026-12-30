module ocn_tb_ahb_lite_smoke_master #(
  parameter logic [31:0] AllowedAddr = '0,
  parameter logic [31:0] DeniedAddr = '0,
  parameter bit TestDenied = 1'b0,
  parameter bit OnlyDenied = 1'b0,
  parameter logic [31:0] DataValue = 32'h51a0_0001,
  parameter int unsigned Iterations = 1,
  parameter int unsigned WatchdogCycles = 10000
) (
  input logic clk_i,
  input logic rst_ni,
  OCN_AHB_LITE.Master ahb,
  output logic done_o,
  output logic error_o
);
  task automatic wait_ready(input logic expected_error);
    int unsigned cycles;
    begin
      cycles = 0;
      do begin
        @(posedge clk_i);
        cycles++;
        if (cycles > WatchdogCycles) begin
          $error("AHB smoke master response timeout address=%h", ahb.haddr);
          error_o = 1'b1;
          return;
        end
      end while (ahb.hready !== 1'b1);
      if (ahb.hresp !== expected_error) begin
        $error("AHB smoke master response mismatch address=%h response=%0b expected=%0b",
               ahb.haddr, ahb.hresp, expected_error);
        error_o = 1'b1;
      end
    end
  endtask

  task automatic write_single(input logic [31:0] address, input logic [31:0] data,
                              input logic expected_error);
    begin
      @(negedge clk_i);
      ahb.haddr = address;
      ahb.htrans = 2'b10;
      ahb.hburst = 3'b000;
      ahb.hwrite = 1'b1;
      ahb.hsize = 3'd2;
      ahb.hprot = 4'b0011;
      wait_ready(1'b0);
      @(negedge clk_i);
      ahb.htrans = 2'b00;
      ahb.hwdata = data;
      wait_ready(expected_error);
    end
  endtask

  task automatic read_single(input logic [31:0] address, input logic expected_error,
                             input logic [31:0] expected_data, input bit check_data);
    begin
      @(negedge clk_i);
      ahb.haddr = address;
      ahb.htrans = 2'b10;
      ahb.hburst = 3'b000;
      ahb.hwrite = 1'b0;
      ahb.hsize = 3'd2;
      ahb.hprot = 4'b0011;
      wait_ready(1'b0);
      @(negedge clk_i);
      ahb.htrans = 2'b00;
      wait_ready(expected_error);
      if (!expected_error && check_data && ahb.hrdata !== expected_data) begin
        $error("AHB smoke master read mismatch address=%h data=%h expected=%h",
               address, ahb.hrdata, expected_data);
        error_o = 1'b1;
      end
    end
  endtask

  initial begin
    time start_time;
    if (Iterations == 0) $fatal(1, "AHB smoke master Iterations must be positive");
    done_o = 1'b0;
    error_o = 1'b0;
    ahb.haddr = '0;
    ahb.htrans = 2'b00;
    ahb.hburst = 3'b000;
    ahb.hwrite = 1'b0;
    ahb.hsize = 3'd2;
    ahb.hprot = 4'b0011;
    ahb.hwdata = '0;
    wait (rst_ni === 1'b1);
    repeat (4) @(posedge clk_i);
    start_time = $time;
    if (OnlyDenied) begin
      write_single(DeniedAddr, DataValue, 1'b1);
      read_single(DeniedAddr, 1'b1, '0, 1'b0);
      $display("SOCGEN_AHB_ONLY_DENIED_PASS address=%08h", DeniedAddr);
    end else begin
      for (int unsigned iteration = 0; iteration < Iterations; iteration++) begin
        write_single(AllowedAddr, DataValue, 1'b0);
        read_single(AllowedAddr, 1'b0, DataValue, 1'b1);
        if (TestDenied && iteration == 0) begin
          read_single(DeniedAddr, 1'b1, '0, 1'b0);
          read_single(AllowedAddr, 1'b0, DataValue, 1'b1);
        end
      end
    end
    $display("SOCGEN_AHB_SMOKE_MASTER_METRICS iterations=%0d elapsed=%0t", Iterations, $time - start_time);
    done_o = 1'b1;
  end
endmodule
