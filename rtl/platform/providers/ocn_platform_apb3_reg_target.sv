// Small APB3 register peripheral for multi-island platform verification.
// Partial writes have already been rejected by the APB4-to-APB3 adapter.
module ocn_platform_apb3_reg_target #(
  parameter int unsigned DataWidth = 32,
  parameter int unsigned ReadyDelay = 0,
  // Test/platform hook for a permanently non-responding legacy peripheral.
  parameter bit NeverReady = 1'b0,
  parameter bit InjectError = 1'b0,
  parameter logic [31:0] ErrorAddr = '0
) (
  input logic clk_i,
  input logic rst_ni,
  OCN_APB3.Slave apb
);
  logic [DataWidth-1:0] data_q;
  logic [31:0] wait_q;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      data_q <= '0;
      wait_q <= '0;
    end else begin
      if (apb.psel && !apb.penable) wait_q <= ReadyDelay;
      else if (apb.psel && apb.penable && (wait_q != 0)) wait_q <= wait_q - 1'b1;
      if (apb.psel && apb.penable && apb.pready && apb.pwrite && !apb.pslverr)
        data_q <= apb.pwdata;
    end
  end

  assign apb.pready = !NeverReady && (wait_q == 0);
  assign apb.prdata = data_q;
  assign apb.pslverr = InjectError && (apb.paddr == ErrorAddr);
endmodule
