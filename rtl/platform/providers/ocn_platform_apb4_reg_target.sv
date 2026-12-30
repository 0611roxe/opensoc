// Small APB4 register peripheral used by the executable FPGA composition.
// It intentionally accepts all byte strobe combinations so the APB4 path is
// observable independently of the APB3 partial-write restriction.
module ocn_platform_apb4_reg_target #(
  parameter int unsigned DataWidth = 32,
  parameter int unsigned ReadyDelay = 0,
  parameter bit NeverReady = 1'b0,
  parameter bit InjectError = 1'b0,
  parameter logic [31:0] ErrorAddr = '0
) (
  input logic clk_i,
  input logic rst_ni,
  APB.Slave apb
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
      if (apb.psel && apb.penable && apb.pready && apb.pwrite && !apb.pslverr) begin
        for (int byte_index = 0; byte_index < DataWidth / 8; byte_index++) begin
          if (apb.pstrb[byte_index]) data_q[byte_index*8 +: 8] <= apb.pwdata[byte_index*8 +: 8];
        end
      end
    end
  end

  assign apb.pready = !NeverReady && (wait_q == 0);
  assign apb.prdata = data_q;
  assign apb.pslverr = InjectError && (apb.paddr == ErrorAddr);
endmodule
