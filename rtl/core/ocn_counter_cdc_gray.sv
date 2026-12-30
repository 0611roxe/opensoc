// Synchronize a monotonically incrementing source-domain counter into a
// destination-domain status register.  The source count is converted to Gray
// before the two-flop crossing so the destination never samples a mixed
// binary value.
module ocn_counter_cdc_gray #(
  parameter int unsigned Width = 32
) (
  input logic src_clk_i,
  input logic src_rst_ni,
  input logic [Width-1:0] src_count_i,
  input logic dst_clk_i,
  input logic dst_rst_ni,
  output logic [Width-1:0] dst_count_o
);
  logic [Width-1:0] src_gray;
  (* ASYNC_REG = "TRUE" *) logic [Width-1:0] dst_gray_meta_q;
  (* ASYNC_REG = "TRUE" *) logic [Width-1:0] dst_gray_sync_q;

  assign src_gray = src_count_i ^ (src_count_i >> 1);
  always_ff @(posedge dst_clk_i or negedge dst_rst_ni) begin
    if (!dst_rst_ni) begin
      dst_gray_meta_q <= '0;
      dst_gray_sync_q <= '0;
    end else begin
      dst_gray_meta_q <= src_gray;
      dst_gray_sync_q <= dst_gray_meta_q;
    end
  end
  always_comb begin
    dst_count_o[Width-1] = dst_gray_sync_q[Width-1];
    for (int index = Width - 2; index >= 0; index--)
      dst_count_o[index] = dst_count_o[index + 1] ^ dst_gray_sync_q[index];
  end
endmodule
