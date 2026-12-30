// Small always-ready AHB-Lite register peripheral for FPGA composition smoke.
module ocn_platform_ahb_lite_reg_target #(
  parameter int unsigned DataWidth = 32,
  parameter int unsigned ReadyDelay = 0,
  parameter bit InjectError = 1'b0,
  parameter logic [31:0] ErrorAddr = '0
) (
  input logic clk_i,
  input logic rst_ni,
  OCN_AHB_LITE.Slave ahb
);
  logic [DataWidth-1:0] data_q;
  logic [31:0] wait_q;
  logic active_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      data_q <= '0;
      wait_q <= '0;
      active_q <= 1'b0;
    end else if (!active_q && ahb.htrans[1]) begin
      // Latch the address/control phase.  The bridge can present HTRANS as
      // IDLE on the completion edge, which is legal AHB-Lite pipelining;
      // completion must be keyed by the outstanding transfer, not HTRANS.
      active_q <= 1'b1;
      wait_q <= ReadyDelay;
    end else if (active_q && (wait_q != 0)) begin
      wait_q <= wait_q - 1'b1;
    end else if (active_q && ahb.hready) begin
      if (ahb.hwrite && !ahb.hresp) data_q <= ahb.hwdata;
      active_q <= 1'b0;
    end
  end

  assign ahb.hready = (ReadyDelay == 0) ? 1'b1 : (active_q && (wait_q == 0));
  assign ahb.hrdata = data_q;
  assign ahb.hresp = InjectError && (ahb.haddr == ErrorAddr);
endmodule
