// AXI-Lite write filter for APB islands.  APB4 cannot usefully represent an
// AXI no-op write, and the upstream axi_lite_to_apb implementation does not
// complete a WSTRB==0 request.  Buffer AW/W independently and complete such
// writes locally with OKAY without issuing an APB transaction.
module ocn_axi_lite_zero_strobe_filter #(
  parameter int unsigned AddrWidth = 32,
  parameter int unsigned DataWidth = 32,
  parameter bit RequireFullStrobe = 1'b0
) (
  input logic clk_i,
  input logic rst_ni,
  AXI_LITE.Slave upstream,
  AXI_LITE.Master downstream
);
  logic aw_pending_q, w_pending_q;
  logic write_active_q, local_bvalid_q;
  axi_pkg::resp_t local_bresp_q;
  logic down_aw_valid_q, down_w_valid_q;
  logic [AddrWidth-1:0] aw_addr_q;
  logic [2:0] aw_prot_q;
  logic [DataWidth-1:0] w_data_q;
  logic [DataWidth/8-1:0] w_strb_q;

  assign upstream.aw_ready = !aw_pending_q && !write_active_q && !local_bvalid_q;
  assign upstream.w_ready = !w_pending_q && !write_active_q && !local_bvalid_q;
  assign upstream.b_valid = local_bvalid_q || (write_active_q && downstream.b_valid);
  assign upstream.b_resp = local_bvalid_q ? local_bresp_q : downstream.b_resp;

  assign downstream.aw_addr = aw_addr_q;
  assign downstream.aw_prot = aw_prot_q;
  assign downstream.aw_valid = down_aw_valid_q;
  assign downstream.w_data = w_data_q;
  assign downstream.w_strb = w_strb_q;
  assign downstream.w_valid = down_w_valid_q;
  assign downstream.b_ready = write_active_q && upstream.b_ready && !local_bvalid_q;

  // Reads are independent of the filtered write path and remain transparent.
  assign downstream.ar_addr = upstream.ar_addr;
  assign downstream.ar_prot = upstream.ar_prot;
  assign downstream.ar_valid = upstream.ar_valid;
  assign upstream.ar_ready = downstream.ar_ready;
  assign upstream.r_data = downstream.r_data;
  assign upstream.r_resp = downstream.r_resp;
  assign upstream.r_valid = downstream.r_valid;
  assign downstream.r_ready = upstream.r_ready;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      aw_pending_q <= 1'b0;
      w_pending_q <= 1'b0;
      write_active_q <= 1'b0;
      local_bvalid_q <= 1'b0;
      local_bresp_q <= axi_pkg::RESP_OKAY;
      down_aw_valid_q <= 1'b0;
      down_w_valid_q <= 1'b0;
      aw_addr_q <= '0;
      aw_prot_q <= '0;
      w_data_q <= '0;
      w_strb_q <= '0;
    end else begin
      if (upstream.aw_valid && upstream.aw_ready) begin
        aw_pending_q <= 1'b1;
        aw_addr_q <= upstream.aw_addr;
        aw_prot_q <= upstream.aw_prot;
      end
      if (upstream.w_valid && upstream.w_ready) begin
        w_pending_q <= 1'b1;
        w_data_q <= upstream.w_data;
        w_strb_q <= upstream.w_strb;
      end
      if (local_bvalid_q && upstream.b_ready) local_bvalid_q <= 1'b0;

      if (aw_pending_q && w_pending_q && !write_active_q && !local_bvalid_q) begin
        aw_pending_q <= 1'b0;
        w_pending_q <= 1'b0;
        if (w_strb_q == '0) begin
          local_bvalid_q <= 1'b1;
          local_bresp_q <= RequireFullStrobe ? axi_pkg::RESP_SLVERR : axi_pkg::RESP_OKAY;
        end else if (RequireFullStrobe && (w_strb_q != '1)) begin
          local_bvalid_q <= 1'b1;
          local_bresp_q <= axi_pkg::RESP_SLVERR;
        end else begin
          write_active_q <= 1'b1;
          down_aw_valid_q <= 1'b1;
          down_w_valid_q <= 1'b1;
        end
      end
      if (down_aw_valid_q && downstream.aw_ready) down_aw_valid_q <= 1'b0;
      if (down_w_valid_q && downstream.w_ready) down_w_valid_q <= 1'b0;
      if (write_active_q && downstream.b_valid && downstream.b_ready) begin
        write_active_q <= 1'b0;
      end
    end
  end
endmodule
