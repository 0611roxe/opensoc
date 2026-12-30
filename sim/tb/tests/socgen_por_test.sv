// Exercise the same reset tree that the project emitter inserts into a SoC.
module socgen_por_test;
  logic fabric_clk = 0, cpu_clk = 0;
  logic fabric_arst_n = 0, cpu_arst = 1;
  always #5 fabric_clk = ~fabric_clk;
  always #7 cpu_clk = ~cpu_clk;

  `include "socgen_por.svh"

  task automatic check_release(input int mode);
    // Assert both resets together between active clock edges.
    @(negedge fabric_clk);
    fabric_arst_n = 0;
    cpu_arst = 1;
    #1;
    if ({socgen_fabric_rst_ni, socgen_cpu_rst_ni, socgen_cpu_release_rst_ni} !== 3'b000)
      $fatal(1, "asynchronous assertion failed");
    repeat (3) @(negedge fabric_clk);
    if (mode != 2) fabric_arst_n = 1;
    if (mode != 1) cpu_arst = 0;
    if (mode != 0) begin
      repeat (8) @(negedge fabric_clk);
      if (socgen_cpu_release_rst_ni !== 1'b0) $fatal(1, "early CPU release");
      if (socgen_fabric_rst_ni !== (mode == 1) || socgen_cpu_rst_ni !== (mode == 2))
        $fatal(1, "incorrect local reset state");
      fabric_arst_n = 1;
      cpu_arst = 0;
    end
    wait (socgen_reset_prereq_ni === 1'b1);
    if (!socgen_cpu_rst_ni || !socgen_fabric_rst_ni) $fatal(1, "early ready");
    for (int i = 1; i <= 4; ++i) begin
      @(posedge fabric_clk);
      #1;
      if (socgen_cpu_release_q[3] !== (i == 4)) $fatal(1, "fabric hold cycle %0d", i);
    end
    wait (socgen_cpu_release_rst_ni === 1'b1);
    $display("SOCGEN_POR_ORDER_PASS mode=%0d", mode);
  endtask

  initial begin
    for (int mode = 0; mode < 3; ++mode) check_release(mode);
    $display("SOCGEN_POR_PASS");
    $finish;
  end
  initial #3000 $fatal(1, "POR timeout");
endmodule
